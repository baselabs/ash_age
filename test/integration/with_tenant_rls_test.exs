# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Integration.WithTenantRlsTest do
  use AshAge.DataCase, async: false
  @moduletag :integration

  alias Ash.Error.Unknown.UnknownError
  alias AshAge.TestRepo

  @guc "ash_age.tenant_id"

  test "a callback exception propagates" do
    assert_raise RuntimeError, "boom", fn ->
      AshAge.with_tenant_rls(TestRepo, @guc, "t1", fn -> raise "boom" end)
    end
  end

  test "a rolling-back fun returns {:error, reason}, preserving the reason" do
    assert {:error, :business_reason} =
             AshAge.with_tenant_rls(TestRepo, @guc, "t1", fn ->
               TestRepo.rollback(:business_reason)
             end)
  end

  test "a database failure setting the tenant returns an error before running the callback" do
    tenant = "private tenant" <> <<0>>

    assert {:error, %UnknownError{error: "database error"} = error} =
             AshAge.with_tenant_rls(TestRepo, @guc, tenant, fn ->
               flunk("the tenant setting must succeed before the callback runs")
             end)

    refute inspect(error) =~ "private tenant"
  end
end
