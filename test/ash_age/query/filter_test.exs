# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Query.FilterTest do
  use ExUnit.Case, async: true

  alias AshAge.Errors.UnsupportedFilter
  alias AshAge.Query
  alias AshAge.Query.Filter
  alias AshAge.Type.Cast

  alias Ash.Query.BooleanExpression
  alias Ash.Query.Function.{Error, If, Type}
  alias Ash.Query.Not

  alias Ash.Query.Operator.{
    Eq,
    GreaterThan,
    GreaterThanOrEqual,
    In,
    IsNil,
    LessThan,
    LessThanOrEqual,
    NotEq
  }

  alias Ash.Query.Ref

  defp q, do: %Query{graph: :g, label: :L, repo: __MODULE__, params: %{}}

  defp ref(name), do: %Ref{attribute: %{name: name}}

  defp typed_ref(name, type), do: %Ref{attribute: %{name: name, type: type, constraints: []}}

  describe "comparison operators" do
    test "eq parameterizes the value (value never appears in the clause)" do
      {:ok, query, clause} = Filter.translate(%Eq{left: ref(:name), right: "Robert'); DROP"}, q())

      assert clause == "n.`name` = $param1"
      assert query.params == %{"param1" => "Robert'); DROP"}
      refute clause =~ "Robert"
    end

    test "eq backtick-quotes a Cypher-keyword attribute name (count)" do
      # `count` collides with the count() aggregate keyword — bare `n.count`
      # mis-parses in AGE (syntax error at the following operator). Property refs
      # must be backtick-quoted on both sides of a write.
      {:ok, query, clause} = Filter.translate(%Eq{left: ref(:count), right: 1}, q())

      assert clause == "n.`count` = $param1"
      assert query.params == %{"param1" => 1}
    end

    test "not_eq" do
      {:ok, query, clause} = Filter.translate(%NotEq{left: ref(:age), right: 30}, q())
      assert clause == "n.`age` <> $param1"
      assert query.params == %{"param1" => 30}
    end

    test "greater_than / less_than" do
      {:ok, _, gt} = Filter.translate(%GreaterThan{left: ref(:age), right: 18}, q())
      {:ok, _, lt} = Filter.translate(%LessThan{left: ref(:age), right: 65}, q())
      assert gt == "n.`age` > $param1"
      assert lt == "n.`age` < $param1"
    end

    test "gte / lte" do
      {:ok, _, gte} = Filter.translate(%GreaterThanOrEqual{left: ref(:age), right: 18}, q())
      {:ok, _, lte} = Filter.translate(%LessThanOrEqual{left: ref(:age), right: 65}, q())
      assert gte == "n.`age` >= $param1"
      assert lte == "n.`age` <= $param1"
    end

    test "in parameterizes the whole list" do
      {:ok, query, clause} = Filter.translate(%In{left: ref(:status), right: ["a", "b"]}, q())
      assert clause == "n.`status` IN $param1"
      assert query.params == %{"param1" => ["a", "b"]}
    end

    test "in with a MapSet right side (the real Ash In shape) parameterizes the whole list" do
      {:ok, query, clause} =
        Filter.translate(%In{left: ref(:status), right: MapSet.new(["a", "b"])}, q())

      assert clause == "n.`status` IN $param1"
      # the param carries the list value (order-independent — MapSet has no order)
      assert query.params |> Map.values() |> List.first() |> Enum.sort() == ["a", "b"]
    end
  end

  test "an incoming predicate uses bound properties and treats absent properties as null" do
    query = %{q() | params: %{"active" => true}}
    predicate = %Eq{left: ref(:active), right: true}

    assert {:ok, bound, "$active = $param2"} = Filter.translate(predicate, query, query.params)
    assert bound.params == %{"active" => true, "param2" => true}

    predicate = %IsNil{left: ref(:missing), right: true}
    assert {:ok, ^query, "null IS NULL"} = Filter.translate(predicate, query, query.params)
    assert {:ok, ^query, "false"} = Filter.translate(false, query)
  end

  describe "is_nil" do
    test "true -> IS NULL, no param" do
      {:ok, query, clause} = Filter.translate(%IsNil{left: ref(:deleted_at), right: true}, q())
      assert clause == "n.`deleted_at` IS NULL"
      assert query.params == %{}
    end

    test "false -> IS NOT NULL" do
      {:ok, _, clause} = Filter.translate(%IsNil{left: ref(:deleted_at), right: false}, q())
      assert clause == "n.`deleted_at` IS NOT NULL"
    end
  end

  describe "boolean expressions" do
    test "and / or nest with parentheses and sequential params" do
      expr = %BooleanExpression{
        op: :and,
        left: %Eq{left: ref(:a), right: 1},
        right: %BooleanExpression{
          op: :or,
          left: %Eq{left: ref(:b), right: 2},
          right: %Eq{left: ref(:c), right: 3}
        }
      }

      {:ok, query, clause} = Filter.translate(expr, q())
      assert clause == "(n.`a` = $param1 AND (n.`b` = $param2 OR n.`c` = $param3))"
      assert query.params == %{"param1" => 1, "param2" => 2, "param3" => 3}
    end

    test "not wraps its clause" do
      {:ok, _, clause} = Filter.translate(%Not{expression: %Eq{left: ref(:a), right: 1}}, q())
      assert clause == "NOT (n.`a` = $param1)"
    end

    test "rejects conditional failure expressions without discarding either branch" do
      condition = %Eq{left: ref(:org_id), right: "org-a"}
      error = %Error{arguments: [:forbidden]}

      for then_value <- [true, false] do
        assert {:error, %UnsupportedFilter{}} =
                 Filter.translate(%If{arguments: [condition, then_value, error]}, q())
      end
    end

    test "rejects expressions in comparison and membership values" do
      type = %Type{arguments: [ref(:other), Ash.Type.Integer, []]}
      error = %Error{arguments: [:invalid]}

      assert {:error, %UnsupportedFilter{}} =
               Filter.translate(%Eq{left: ref(:count), right: type}, q())

      assert {:error, %UnsupportedFilter{}} =
               Filter.translate(%In{left: ref(:count), right: [1, error]}, q())
    end

    test "a bare Error node in a filter is rejected (unsupported)" do
      assert {:error, %UnsupportedFilter{}} = Filter.translate(%Error{arguments: [:x]}, q())
    end
  end

  describe "value casting" do
    test "DateTime is cast to an ISO8601 string parameter" do
      dt = ~U[2026-06-30 12:00:00Z]
      {:ok, query, _} = Filter.translate(%Eq{left: ref(:inserted_at), right: dt}, q())
      assert query.params == %{"param1" => "2026-06-30T12:00:00Z"}
    end

    test "Date is cast to an ISO8601 string parameter" do
      {:ok, query, _} = Filter.translate(%Eq{left: ref(:dob), right: ~D[2000-01-01]}, q())
      assert query.params == %{"param1" => "2000-01-01"}
    end

    test "a timestamp filter binds the same microsecond value as a stored property" do
      assert {:ok, constraints} = Ash.Type.init(:utc_datetime_usec, [])
      dt = ~U[2026-06-30 12:00:00.000000Z]
      spec = {:utc_datetime_usec, constraints}

      ref = %Ref{
        attribute: %{name: :recorded_at, type: :utc_datetime_usec, constraints: constraints}
      }

      assert {:ok, query, _} = Filter.translate(%Eq{left: ref, right: dt}, q())
      wire = Cast.serialize_value(dt, spec)
      assert wire == "2026-06-30T12:00:00.000000Z"
      assert query.params == %{"param1" => wire}
    end
  end

  describe "unsupported filters" do
    test "returns an UnsupportedFilter error for anything not pushed down" do
      assert {:error, %UnsupportedFilter{}} = Filter.translate(%{some: :unknown_expr}, q())
    end
  end

  describe "binary-storage attribute encoding" do
    test "eq on a binary-storage attribute sends the tagged form" do
      raw = <<0, 255, 1>>

      {:ok, query, clause} =
        Filter.translate(%Eq{left: typed_ref(:payload, Ash.Type.Binary), right: raw}, q())

      assert clause == "n.`payload` = $param1"
      assert query.params == %{"param1" => Cast.encode_binary(raw)}
    end

    test "in on a binary-storage attribute encodes every element" do
      raws = [<<1, 255>>, <<2, 254>>]

      {:ok, query, clause} =
        Filter.translate(%In{left: typed_ref(:payload, Ash.Type.Binary), right: raws}, q())

      assert clause == "n.`payload` IN $param1"
      assert query.params == %{"param1" => Enum.map(raws, &Cast.encode_binary/1)}
    end

    test "not_eq on a binary-storage attribute sends the tagged form" do
      raw = <<0, 255, 1>>

      {:ok, query, clause} =
        Filter.translate(%NotEq{left: typed_ref(:payload, Ash.Type.Binary), right: raw}, q())

      assert clause == "n.`payload` <> $param1"
      assert query.params == %{"param1" => Cast.encode_binary(raw)}
    end

    test "attribute-to-attribute comparison is UnsupportedFilter, not a poisoned param" do
      # A Ref on the RIGHT side has no bindable value; binding the struct would
      # surface downstream as a misleading "params not JSON-encodable" error.
      right = %Ref{attribute: %{name: :other, type: Ash.Type.String, constraints: []}}

      for op <- [Eq, NotEq, In] do
        assert {:error, %UnsupportedFilter{field: :payload}} =
                 Filter.translate(
                   struct(op, left: typed_ref(:payload, Ash.Type.Binary), right: right),
                   q()
                 )
      end

      # Range arms use a NON-binary left deliberately: a binary left is already
      # rejected by rangeable/2 with the same field, which would make these
      # assertions vacuous for the Ref-right guard itself.
      for op <- [GreaterThan, LessThan, GreaterThanOrEqual, LessThanOrEqual] do
        assert {:error, %UnsupportedFilter{field: :age}} =
                 Filter.translate(
                   struct(op, left: typed_ref(:age, Ash.Type.Integer), right: right),
                   q()
                 )
      end
    end

    test "a Ref nested in an in-list is UnsupportedFilter, not a poisoned param" do
      nested = %Ref{attribute: %{name: :other, type: Ash.Type.Binary, constraints: []}}

      assert {:error, %UnsupportedFilter{field: :payload}} =
               Filter.translate(
                 %In{left: typed_ref(:payload, Ash.Type.Binary), right: [<<1>>, nested]},
                 q()
               )
    end

    test "eq on a string attribute is untouched (tenant filters stay raw)" do
      {:ok, query, _} =
        Filter.translate(%Eq{left: typed_ref(:tenant_id, Ash.Type.String), right: "t1"}, q())

      assert query.params == %{"param1" => "t1"}
    end

    test "a ref without a type passes the value through unchanged" do
      {:ok, query, _} = Filter.translate(%Eq{left: ref(:name), right: "x"}, q())
      assert query.params == %{"param1" => "x"}
    end

    test "range operators on a binary-storage attribute are UnsupportedFilter" do
      for op <- [GreaterThan, LessThan, GreaterThanOrEqual, LessThanOrEqual] do
        assert {:error, %UnsupportedFilter{field: :payload}} =
                 Filter.translate(
                   struct(op, left: typed_ref(:payload, Ash.Type.Binary), right: <<1>>),
                   q()
                 )
      end
    end

    test "range operators on non-binary attributes still work" do
      {:ok, _query, clause} =
        Filter.translate(%GreaterThan{left: typed_ref(:age, Ash.Type.Integer), right: 30}, q())

      assert clause == "n.`age` > $param1"
    end
  end

  describe "string-function predicates (contains / string_starts_with / string_ends_with)" do
    alias Ash.Query.Function.{Contains, StringEndsWith, StringStartsWith}

    test "contains translates to a parameterized Cypher CONTAINS" do
      {:ok, query, clause} =
        Filter.translate(
          %Contains{arguments: [ref(:name), "Robert'); DROP"]},
          q()
        )

      assert clause == "n.`name` CONTAINS $param1"
      assert query.params == %{"param1" => "Robert'); DROP"}
    end

    test "string_starts_with / string_ends_with translate to STARTS WITH / ENDS WITH" do
      {:ok, _, sw} =
        Filter.translate(%StringStartsWith{arguments: [ref(:name), "Rob"]}, q())

      {:ok, _, ew} = Filter.translate(%StringEndsWith{arguments: [ref(:name), "ert"]}, q())

      assert sw == "n.`name` STARTS WITH $param1"
      assert ew == "n.`name` ENDS WITH $param1"
    end

    test "backtick-quotes a Cypher-keyword attribute name" do
      {:ok, _query, clause} =
        Filter.translate(%Contains{arguments: [ref(:count), "x"]}, q())

      assert clause == "n.`count` CONTAINS $param1"
    end

    test "a :ci_string attribute fails closed (Cypher CONTAINS is case-sensitive)" do
      assert {:error, %AshAge.Errors.UnsupportedFilter{}} =
               Filter.translate(
                 %Contains{arguments: [typed_ref(:name, Ash.Type.CiString), "x"]},
                 q()
               )
    end

    test "a NewType wrapping :ci_string fails closed too (storage_class resolution)" do
      defmodule WrappedCi do
        use Ash.Type.NewType, subtype_of: :ci_string
      end

      assert {:error, %AshAge.Errors.UnsupportedFilter{}} =
               Filter.translate(
                 %Contains{arguments: [typed_ref(:name, WrappedCi), "x"]},
                 q()
               )
    end

    test "a column-to-column string predicate fails closed (not a JSON-encode error)" do
      assert {:error, %AshAge.Errors.UnsupportedFilter{}} =
               Filter.translate(
                 %Contains{arguments: [ref(:name), ref(:other)]},
                 q()
               )
    end

    test "a %Ash.CiString{} VALUE fails closed (case-insensitive semantics untranslatable)" do
      assert {:error, %AshAge.Errors.UnsupportedFilter{}} =
               Filter.translate(
                 %Contains{arguments: [ref(:name), %Ash.CiString{string: "x"}]},
                 q()
               )
    end
  end
end
