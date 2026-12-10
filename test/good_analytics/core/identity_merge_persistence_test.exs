defmodule GoodAnalytics.Core.IdentityMergePersistenceTest do
  use GoodAnalytics.DataCase, async: false

  alias GoodAnalytics.Core.IdentityResolver
  alias GoodAnalytics.Core.Visitors
  alias GoodAnalytics.Core.Visitors.Visitor

  for key <- [:person_email, :person_external_id] do
    @identity_key key
    test "#{key} collision preserves identifiers after a database reload" do
      workspace_id = Uniq.UUID.uuid7()
      identity = %{@identity_key => "identity-#{Uniq.UUID.uuid7()}@example.test"}
      primary = visitor(workspace_id, %{anonymous_ids: ["first-cookie"]})
      {:ok, primary} = IdentityResolver.identify(primary, identity)
      click_id = Uniq.UUID.uuid7()

      duplicate =
        visitor(workspace_id, %{
          anonymous_ids: ["returning-cookie"],
          fingerprints: ["device-fingerprint"],
          click_ids: [click_id]
        })

      {:ok, merged} = IdentityResolver.identify(duplicate, identity)
      assert merged.id == primary.id
      persisted = Visitors.get_visitor(primary.id)
      assert "returning-cookie" in persisted.anonymous_ids
      assert "device-fingerprint" in persisted.fingerprints
      assert click_id in persisted.click_ids

      for signal <- [
            %{anonymous_id: "returning-cookie"},
            %{fingerprint: "device-fingerprint"},
            %{click_id: click_id},
            %{anonymous_id: "returning-cookie"}
          ] do
        assert {:ok, %{id: id}} = IdentityResolver.resolve(signal, workspace_id: workspace_id)
        assert id == primary.id
      end

      assert Visitors.get_visitor(duplicate.id).status == "merged"

      assert {:ok, other} =
               IdentityResolver.resolve(%{anonymous_id: "returning-cookie"},
                 workspace_id: Uniq.UUID.uuid7()
               )

      refute other.id == primary.id
    end
  end

  test "persists merged attribution and geo, including fields absent from incoming signals" do
    workspace_id = Uniq.UUID.uuid7()
    first_partner = Uniq.UUID.uuid7()
    last_partner = Uniq.UUID.uuid7()
    first_link = Uniq.UUID.uuid7()
    last_link = Uniq.UUID.uuid7()
    first_click = Uniq.UUID.uuid7()
    last_click = Uniq.UUID.uuid7()
    older = DateTime.add(DateTime.utc_now(), -120, :second)
    newer = DateTime.add(older, 60, :second)
    touch1 = %{"timestamp" => DateTime.to_iso8601(older), "platform" => "first"}
    touch2 = %{"timestamp" => DateTime.to_iso8601(newer), "platform" => "second"}

    primary =
      visitor(workspace_id, %{
        first_seen_at: older,
        last_seen_at: older,
        click_id_params: %{"first" => "a"},
        attribution_path: [touch1]
      })

    duplicate =
      visitor(workspace_id, %{
        first_seen_at: newer,
        last_seen_at: newer,
        click_id_params: %{"second" => "b"},
        attribution_path: [touch2],
        geo: %{"country_code" => "GB"},
        first_partner_id: first_partner,
        first_referral_link_id: first_link,
        first_referral_click_id: first_click,
        last_partner_id: last_partner,
        last_referral_link_id: last_link,
        last_referral_click_id: last_click
      })

    assert {:ok, _} = IdentityResolver.merge_visitors(primary, [duplicate], %{})
    persisted = Visitors.get_visitor(primary.id)
    assert persisted.click_id_params == %{"first" => "a", "second" => "b"}
    assert persisted.attribution_path == [touch1, touch2]
    assert persisted.geo == %{"country_code" => "GB"}
    assert persisted.first_partner_id == first_partner
    assert persisted.first_referral_link_id == first_link
    assert persisted.first_referral_click_id == first_click
    assert persisted.last_partner_id == last_partner
    assert persisted.last_referral_link_id == last_link
    assert persisted.last_referral_click_id == last_click
  end

  test "merges current persisted signals and preserves geo enriched after candidate loading" do
    workspace_id = Uniq.UUID.uuid7()
    primary = visitor(workspace_id, %{anonymous_ids: ["first-cookie"]})
    duplicate = visitor(workspace_id, %{geo: %{"country_code" => "GB"}})

    assert {:ok, 1} = Visitors.maybe_set_geo(primary.id, %{"country_code" => "US"})
    assert {:ok, _} = IdentityResolver.update_visitor(primary, %{anonymous_id: "later-cookie"})
    assert {:ok, _} = IdentityResolver.update_visitor(duplicate, %{fingerprint: "later-device"})

    assert {:ok, merged} = IdentityResolver.merge_visitors(primary, [duplicate], %{})
    persisted = Visitors.get_visitor(primary.id)
    assert persisted.geo == %{"country_code" => "US"}
    assert merged.geo == persisted.geo
    assert "later-cookie" in persisted.anonymous_ids
    assert "later-device" in persisted.fingerprints
  end

  test "rejects candidates already merged by another request without redirecting their merge" do
    workspace_id = Uniq.UUID.uuid7()
    primary = visitor(workspace_id, %{})
    duplicate = visitor(workspace_id, %{})
    other = visitor(workspace_id, %{})
    assert {:ok, _} = IdentityResolver.merge_visitors(other, [duplicate], %{})

    assert {:error, :stale_merge_candidates} =
             IdentityResolver.merge_visitors(primary, [duplicate], %{})

    assert Visitors.get_visitor(duplicate.id).merged_into_id == other.id
  end

  test "rejects candidates from another workspace" do
    primary = visitor(Uniq.UUID.uuid7(), %{})
    duplicate = visitor(Uniq.UUID.uuid7(), %{anonymous_ids: ["other-workspace"]})

    assert {:error, :stale_merge_candidates} =
             IdentityResolver.merge_visitors(primary, [duplicate], %{})

    assert Visitors.get_visitor(duplicate.id).status != "merged"
    assert Visitors.get_visitor(primary.id).anonymous_ids == []
  end

  test "browse anonymously, sign up elsewhere, and log in on original browser without unique collision" do
    workspace_id = Uniq.UUID.uuid7()
    ext_id = "user-#{Uniq.UUID.uuid7()}"
    email = "ada-#{Uniq.UUID.uuid7()}@example.test"
    older = DateTime.add(DateTime.utc_now(), -120, :second)
    newer = DateTime.add(older, 60, :second)

    # 1. Anonymous browsing creates older visitor A.
    anon_a =
      visitor(workspace_id, %{
        anonymous_ids: ["browser-cookie"],
        ga_id: "ga-browser",
        first_seen_at: older,
        last_seen_at: older
      })

    # 2. Sign-up creates newer visitor B and identifies it with external_id + email.
    signup_b =
      visitor(workspace_id, %{
        anonymous_ids: ["signup-cookie"],
        first_seen_at: newer,
        last_seen_at: newer
      })

    {:ok, signup_b} =
      IdentityResolver.identify(signup_b, %{
        person_external_id: ext_id,
        person_email: email,
        person_phone: "+15550100",
        person_name: "Ada",
        person_metadata: %{"plan" => "pro"}
      })

    # 3. Log in from the original browser: resolve merges newer B into older A.
    assert {:ok, survivor} =
             GoodAnalytics.resolve_visitor(
               %{anonymous_id: "browser-cookie", person_external_id: ext_id},
               workspace_id: workspace_id
             )

    assert survivor.id == anon_a.id
    assert survivor.status == "identified"
    assert survivor.person_external_id == ext_id
    assert survivor.person_email == email
    assert survivor.person_phone == "+15550100"
    assert survivor.person_name == "Ada"
    assert survivor.person_metadata == %{"plan" => "pro"}
    assert survivor.identified_at == signup_b.identified_at

    merged_b = Visitors.get_visitor(signup_b.id)
    assert merged_b.status == "merged"
    assert merged_b.merged_into_id == anon_a.id
    assert merged_b.person_external_id == nil

    assert Visitors.get_by_external_id(workspace_id, ext_id).id == anon_a.id

    # 4. Subsequent identify/2 on the survivor succeeds without colliding on merged B.
    assert {:ok, identified} =
             GoodAnalytics.identify(survivor, %{
               person_external_id: ext_id,
               person_email: email,
               person_name: "Ada Lovelace"
             })

    assert identified.id == anon_a.id
    assert identified.person_external_id == ext_id
    assert identified.person_name == "Ada Lovelace"
    assert identified.identified_at == signup_b.identified_at
  end

  for key <- [:person_external_id, :person_email] do
    @collision_key key
    test "identify/2 succeeds when older anonymous visitor collides on #{key} with newer identified visitor" do
      workspace_id = Uniq.UUID.uuid7()
      ext_id = "ext-#{Uniq.UUID.uuid7()}"
      email = "older-#{Uniq.UUID.uuid7()}@example.test"
      older = DateTime.add(DateTime.utc_now(), -120, :second)
      newer = DateTime.add(older, 60, :second)

      anon_a =
        visitor(workspace_id, %{
          anonymous_ids: ["older-anon"],
          first_seen_at: older,
          last_seen_at: older
        })

      identified_b =
        visitor(workspace_id, %{
          anonymous_ids: ["newer-identified"],
          first_seen_at: newer,
          last_seen_at: newer
        })

      {:ok, identified_b} =
        IdentityResolver.identify(identified_b, %{
          person_external_id: ext_id,
          person_email: email,
          person_phone: "+15550123",
          person_name: "Grace"
        })

      identify_attrs =
        case @collision_key do
          :person_external_id -> %{person_external_id: ext_id}
          :person_email -> %{person_email: email}
        end

      assert {:ok, result} = IdentityResolver.identify(anon_a, identify_attrs)
      assert result.id == anon_a.id
      assert result.status == "identified"
      assert result.person_external_id == ext_id
      assert result.person_email == email
      assert result.person_phone == "+15550123"
      assert result.person_name == "Grace"
      assert result.identified_at == identified_b.identified_at

      merged_b = Visitors.get_visitor(identified_b.id)
      assert merged_b.status == "merged"
      assert merged_b.merged_into_id == anon_a.id
      assert merged_b.person_external_id == nil
    end
  end

  test "merge preserves survivor person fields, fills missing ones, merges metadata, and never downgrades status" do
    workspace_id = Uniq.UUID.uuid7()
    earlier = DateTime.add(DateTime.utc_now(), -300, :second)
    later = DateTime.add(earlier, 120, :second)

    primary =
      visitor(workspace_id, %{
        first_seen_at: earlier,
        last_seen_at: later,
        status: "customer",
        person_external_id: "primary-ext",
        person_email: "primary@example.test",
        person_metadata: %{"tier" => "enterprise"},
        identified_at: later
      })

    duplicate =
      visitor(workspace_id, %{
        first_seen_at: later,
        last_seen_at: later,
        status: "identified",
        person_external_id: "dup-ext",
        person_email: "dup@example.test",
        person_phone: "+15550199",
        person_name: "Grace Hopper",
        person_metadata: %{"tier" => "starter", "source" => "referral"},
        identified_at: earlier
      })

    assert {:ok, merged} = IdentityResolver.merge_visitors(primary, [duplicate], %{})
    persisted = Visitors.get_visitor(primary.id)

    assert persisted.status == "customer"
    assert persisted.person_external_id == "primary-ext"
    assert persisted.person_email == "primary@example.test"
    assert persisted.person_phone == "+15550199"
    assert persisted.person_name == "Grace Hopper"
    assert persisted.person_metadata == %{"tier" => "enterprise", "source" => "referral"}
    assert persisted.identified_at == earlier
    assert merged.person_external_id == "primary-ext"

    merged_dup = Visitors.get_visitor(duplicate.id)
    assert merged_dup.status == "merged"
    assert merged_dup.person_external_id == nil
  end

  defp visitor(workspace_id, attrs) do
    now = DateTime.utc_now()

    %Visitor{id: Uniq.UUID.uuid7()}
    |> Visitor.changeset(
      Map.merge(%{workspace_id: workspace_id, first_seen_at: now, last_seen_at: now}, attrs)
    )
    |> TestRepo.insert!(prefix: GoodAnalytics.schema_name())
  end
end
