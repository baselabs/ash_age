# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.ErrorsTest do
  @moduledoc "Error messages must never leak filtered values or DB row contents."
  use ExUnit.Case, async: true

  alias AshAge.DataLayer
  alias AshAge.Errors.{CreateFailed, QueryFailed, UnsupportedFilter, UpdateFailed}
  alias AshAge.Query
  alias AshAge.Query.Filter

  alias Ash.Query.Function.Contains
  alias Ash.Query.Operator.Has
  alias Ash.Query.Ref

  defp q, do: %Query{resource: __MODULE__, graph: :g, label: :L, repo: __MODULE__, params: %{}}
  defp ref(name), do: %Ref{attribute: %{name: name}}

  describe "UnsupportedFilter redaction" do
    test "renders the operator and field, never a value" do
      msg = Exception.message(UnsupportedFilter.exception(operator: Contains, field: :tags))
      assert msg =~ "Contains"
      assert msg =~ "tags"
    end

    test "an unsupported operator's filtered value never reaches the error message" do
      secret = "SSN-123-45-6789"

      # Fragment is genuinely unsupported (contains/starts/ends_with became
      # supported in 2.1.0; this property needs an operator that still rejects).
      {:error, err} =
        Filter.translate(
          %Ash.Query.Function.Fragment{arguments: ["WHERE name = #{secret}"]},
          q()
        )

      refute Exception.message(err) =~ secret
      assert Exception.message(err) =~ "Fragment"
    end

    test "still names the field when Ref.attribute is a bare atom (not a %{name: _} map)" do
      {:error, err} =
        Filter.translate(%Has{left: %Ref{attribute: :name}, right: "x"}, q())

      assert Exception.message(err) =~ "Has"
      assert Exception.message(err) =~ "name"
    end
  end

  describe "database error normalization" do
    test "classifies constraint failures without retaining driver fields" do
      raw = %Postgrex.Error{
        message: "rejected private value",
        postgres: %{
          code: :unique_violation,
          constraint: "name_private_value",
          detail: "duplicate private value"
        }
      }

      assert %Ash.Error.Changes.InvalidChanges{value: nil} =
               error = DataLayer.normalize_db_error(raw, :write)

      assert Exception.message(error) == "conflicts with an existing record"
      refute inspect(error) =~ "private"
    end

    test "classifies input failures according to where the value was supplied" do
      raw = %Postgrex.Error{
        message: "rejected private value",
        postgres: %{code: :invalid_text_representation, detail: "private value"}
      }

      assert %Ash.Error.Query.InvalidFilterValue{value: nil} =
               read_error = DataLayer.normalize_db_error(raw, :read)

      assert %Ash.Error.Changes.InvalidChanges{value: nil} =
               write_error = DataLayer.normalize_db_error(raw, :write)

      refute inspect(read_error) =~ "private"
      refute inspect(write_error) =~ "private"
    end

    test "renders unclassified database failures without retaining driver fields" do
      raw = %Postgrex.Error{
        message: "private failure",
        query: "private query",
        postgres: %{code: :syntax_error, message: "private detail"}
      }

      assert %Ash.Error.Unknown.UnknownError{error: "database error", value: nil} =
               error = DataLayer.normalize_db_error(raw, :read)

      refute inspect(error) =~ "private"
    end
  end

  describe "error message structural redaction (a raw driver error never inspects through message/1)" do
    test "QueryFailed.message/1 redacts a %Postgrex.Error{} reason" do
      error =
        QueryFailed.exception(
          query: "AGE read query",
          reason: %Postgrex.Error{postgres: %{code: "42601", message: "SECRET-sql-detail"}}
        )

      msg = Exception.message(error)

      refute msg =~ "SECRET-sql-detail"
      assert msg =~ "database error"
    end

    test "QueryFailed.message/1 still shows an already-redacted binary reason" do
      error =
        QueryFailed.exception(
          query: "AGE read query",
          reason: "database error (23505)"
        )

      assert Exception.message(error) =~ "23505"
    end

    test "UpdateFailed.message/1 redacts a %Postgrex.Error{} reason" do
      error =
        UpdateFailed.exception(
          resource: SomeResource,
          reason: %Postgrex.Error{postgres: %{code: "23505", detail: "SECRET-key=(1)"}}
        )

      msg = Exception.message(error)

      refute msg =~ "SECRET-key"
      assert msg =~ "database error"
    end

    test "wrapped {:error, %Postgrex.Error{}} tuples redact recursively" do
      error =
        QueryFailed.exception(
          query: "AGE read query",
          reason: {:error, %Postgrex.Error{postgres: %{message: "SECRET-detail"}}}
        )

      msg = Exception.message(error)

      refute msg =~ "SECRET-detail"
      assert msg =~ "{:error, database error (redacted)}"
    end

    test "driver return tuples of ANY arity redact element-wise" do
      error =
        QueryFailed.exception(
          query: "AGE read query",
          reason: {:error, :insert, %Postgrex.Error{postgres: %{message: "SECRET-tuple"}}, %{}}
        )

      msg = Exception.message(error)

      refute msg =~ "SECRET-tuple"
      assert msg =~ "{:error, :insert, database error (redacted)"
    end

    test "%Jason.EncodeError{} redacts (its message can carry the offending bytes)" do
      error =
        QueryFailed.exception(
          query: "AGE read query",
          reason: %Jason.EncodeError{message: "SECRET-bytes"}
        )

      msg = Exception.message(error)

      refute msg =~ "SECRET-bytes"
      assert msg =~ "redacted"
    end

    test "any other struct keeps only its structural name (DBConnection errors)" do
      error =
        UpdateFailed.exception(
          resource: SomeResource,
          reason: %DBConnection.ConnectionError{message: "SECRET-conn"}
        )

      msg = Exception.message(error)

      refute msg =~ "SECRET-conn"
      assert msg =~ "redacted"
    end

    test "CreateFailed.message/1 redacts raw reasons (the write path carries encode errors)" do
      error =
        CreateFailed.exception(
          resource: SomeResource,
          reason: %Postgrex.Error{postgres: %{detail: "SECRET-create"}}
        )

      msg = Exception.message(error)

      refute msg =~ "SECRET-create"
      assert msg =~ "database error"
    end

    test "QueryFailed.message/1 redacts a non-binary query field (a struct could carry params)" do
      error =
        QueryFailed.exception(query: %{params: %{"p1" => "SECRET-param"}}, reason: "static")

      msg = Exception.message(error)

      refute msg =~ "SECRET-param"
    end
  end
end
