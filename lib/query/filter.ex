# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Query.Filter do
  @moduledoc """
  Translates Ash.Filter into Cypher WHERE clauses.

  Only handles filter operations that AGE actually supports.
  Returns {:error, %UnsupportedFilter{}} for anything we can't push down.

  ## Supported operators:
  - eq, not_eq, gt, lt, gte, lte
  - in, is_nil
  - and, or, not

  ## Supported string predicates (case-SENSITIVE — Cypher's operators):
  - contains / string_starts_with / string_ends_with over plain `:string`
    attributes (`:ci_string` attributes and `Ash.CiString` values fail closed:
    openCypher has no case-insensitive form)

  ## NOT supported (returns error):
  - like, ilike
  - Aggregate subqueries
  - Exists subqueries
  """

  alias AshAge.DataLayer.Info
  alias AshAge.Errors.UnsupportedFilter
  alias AshAge.Query
  alias AshAge.Type.Cast

  @doc "Translate an Ash filter expression into a Cypher WHERE fragment + parameters"
  @spec translate(term(), Query.t()) :: {:ok, Query.t(), String.t()} | {:error, term()}
  def translate(filter, query), do: translate(filter, query, :vertex)

  @doc false
  def translate(%Ash.Filter{expression: nil}, query, _source), do: {:ok, query, ""}

  def translate(%Ash.Filter{expression: expression}, query, source) do
    do_translate(expression, query, source)
  end

  def translate(filter, query, source) do
    do_translate(filter, query, source)
  end

  @doc false
  def index_predicate(nil, _properties), do: {:ok, ""}

  def index_predicate(filter, properties) do
    with {:ok, _query, sql} <- translate(filter, %Query{}, {:index, properties}) do
      {:ok, sql}
    end
  end

  @doc false
  def index_property(property) do
    property = AshAge.Migration.validate_identifier!(property)
    ~s|ag_catalog.agtype_access_operator(properties, '"#{property}"'::ag_catalog.agtype)|
  end

  # Boolean expressions
  defp do_translate(%Ash.Query.BooleanExpression{op: :and, left: l, right: r}, query, source) do
    with {:ok, query, left_clause} <- do_translate(l, query, source),
         {:ok, query, right_clause} <- do_translate(r, query, source) do
      {:ok, query, "(#{left_clause} AND #{right_clause})"}
    end
  end

  defp do_translate(%Ash.Query.BooleanExpression{op: :or, left: l, right: r}, query, source) do
    with {:ok, query, left_clause} <- do_translate(l, query, source),
         {:ok, query, right_clause} <- do_translate(r, query, source) do
      {:ok, query, "(#{left_clause} OR #{right_clause})"}
    end
  end

  defp do_translate(%Ash.Query.Not{expression: expr}, query, source) do
    with {:ok, query, clause} <- do_translate(expr, query, source) do
      {:ok, query, "NOT (#{clause})"}
    end
  end

  defp do_translate(true, query, _source), do: {:ok, query, "true"}
  defp do_translate(false, query, _source), do: {:ok, query, "false"}

  @comparisons %{
    Ash.Query.Operator.Eq => "=",
    Ash.Query.Operator.NotEq => "<>",
    Ash.Query.Operator.GreaterThan => ">",
    Ash.Query.Operator.LessThan => "<",
    Ash.Query.Operator.GreaterThanOrEqual => ">=",
    Ash.Query.Operator.LessThanOrEqual => "<="
  }

  defp do_translate(%mod{left: %Ash.Query.Ref{attribute: attr}, right: value}, query, source)
       when is_map_key(@comparisons, mod) do
    with :ok <- rangeable(attr, mod),
         :ok <- require_literal(value, mod, attr) do
      {query, right} = operand(query, cast_value(value, attr), source)
      {:ok, query, comparison(prop_ref(attr, query, source), @comparisons[mod], right, source)}
    end
  end

  # IN operator
  #
  # Ash's `In` operator stores `right` as a MapSet (In.new/2); normalize to a
  # list and reuse the list emission below. AGE binds `n.attr IN $param` with a
  # JSON list. An empty set matches nothing.
  defp do_translate(
         %Ash.Query.Operator.In{left: %Ash.Query.Ref{} = ref, right: %MapSet{} = values},
         query,
         source
       ) do
    do_translate(%Ash.Query.Operator.In{left: ref, right: MapSet.to_list(values)}, query, source)
  end

  defp do_translate(
         %Ash.Query.Operator.In{left: %Ash.Query.Ref{attribute: attr}, right: values},
         query,
         source
       )
       when is_list(values) do
    with :ok <- require_literal(values, Ash.Query.Operator.In, attr) do
      {query, right} = operand(query, Enum.map(values, &cast_value(&1, attr)), source)
      {:ok, query, comparison(prop_ref(attr, query, source), "IN", right, source)}
    end
  end

  # IS NULL / IS NOT NULL
  defp do_translate(
         %Ash.Query.Operator.IsNil{left: %Ash.Query.Ref{attribute: attr}, right: true},
         query,
         source
       ) do
    {:ok, query, "#{prop_ref(attr, query, source)} IS NULL"}
  end

  defp do_translate(
         %Ash.Query.Operator.IsNil{left: %Ash.Query.Ref{attribute: attr}, right: false},
         query,
         source
       ) do
    {:ok, query, "#{prop_ref(attr, query, source)} IS NOT NULL"}
  end

  # String-function predicates. openCypher's CONTAINS / STARTS WITH / ENDS WITH
  # are CASE-SENSITIVE — a :ci_string attribute or %Ash.CiString{} value asks
  # for case-insensitive semantics Cypher cannot express, so those fail closed
  # (silently downcasting to case-sensitive would return wrong rows).
  @string_predicates %{
    Ash.Query.Function.Contains => "CONTAINS",
    Ash.Query.Function.StringStartsWith => "STARTS WITH",
    Ash.Query.Function.StringEndsWith => "ENDS WITH"
  }

  defp do_translate(
         %mod{arguments: [%Ash.Query.Ref{attribute: attr}, value]},
         query,
         source
       )
       when mod in [
              Ash.Query.Function.Contains,
              Ash.Query.Function.StringStartsWith,
              Ash.Query.Function.StringEndsWith
            ] do
    with :ok <- require_literal(value, @string_predicates[mod], attr),
         :ok <- string_predicate_case_sensitive(mod, attr, value) do
      {query, right} = operand(query, cast_value(value, attr), source)
      left = prop_ref(attr, query, source)
      {:ok, query, comparison(left, @string_predicates[mod], right, source)}
    end
  end

  # Catch-all: unsupported filter. Surface only the operator/function module and
  # the referenced field name (both structural) — never the filtered value, which
  # may be PII/secret.
  defp do_translate(expr, _query, _source) do
    {operator, field} = unsupported_shape(expr)
    {:error, UnsupportedFilter.exception(operator: operator, field: field)}
  end

  defp require_literal(value, operator, attr) do
    if Ash.Expr.expr?(value) do
      {:error, UnsupportedFilter.exception(operator: operator, field: attr.name)}
    else
      :ok
    end
  end

  defp string_predicate_case_sensitive(mod, attr, value) do
    # Resolve through the ONE type home (Cast.storage_class) so NewType
    # wrappers of :ci_string are caught, not just the bare type atoms.
    ci_attr? = Cast.storage_class(attr_type(attr), attr_constraints(attr)) == :ci_string

    if ci_attr? or is_struct(value, Ash.CiString) do
      {:error, UnsupportedFilter.exception(operator: @string_predicates[mod], field: attr.name)}
    else
      :ok
    end
  end

  # Value casting for AGE compatibility, typed by the ref's attribute (type AND
  # constraints — the same inputs rangeable/2 and the verifiers resolve with).
  # Binary-storage values are tagged (so equality matches the stored wire form —
  # deterministic-encryption search); dates become ISO8601; refs without a type
  # (bare maps in unit tests, non-attribute refs) pass values through unchanged.
  defp cast_value(value, attr) do
    Cast.serialize_value(value, {attr_type(attr), attr_constraints(attr)})
  end

  defp operand(query, value, {:index, _properties}), do: {query, index_literal(value)}
  defp operand(query, value, _source), do: Query.add_param(query, value)

  defp index_literal(nil), do: "NULL::ag_catalog.agtype"

  defp index_literal(value) do
    # Encode each JSON byte so a declared constant cannot end either the SQL
    # literal or the dollar-quoted migration statement.
    bytes =
      for <<byte <- Jason.encode!(value)>>, do: "\\x" <> Base.encode16(<<byte>>, case: :lower)

    "E'#{IO.iodata_to_binary(bytes)}'::ag_catalog.agtype"
  end

  defp comparison(left, "IN", right, {:index, _properties}) do
    "ag_catalog.agtype_eq(ag_catalog.agtype_in_operator(#{right}, #{left}), 'true'::ag_catalog.agtype)"
  end

  defp comparison(left, "CONTAINS", right, {:index, _properties}) do
    "ag_catalog.agtype_eq(ag_catalog.agtype_string_match_contains(#{left}, #{right}), 'true'::ag_catalog.agtype)"
  end

  # AGE marks its prefix and suffix functions STABLE. PostgreSQL requires
  # IMMUTABLE index predicates. The stored values here are JSON strings.
  defp comparison(left, "STARTS WITH", right, {:index, _properties}) do
    "pg_catalog.starts_with(#{index_string(left)}, #{index_string(right)})"
  end

  defp comparison(left, "ENDS WITH", right, {:index, _properties}) do
    left = index_string(left)
    right = index_string(right)
    ~s|pg_catalog.right(#{left}, pg_catalog.char_length(#{right})) COLLATE "C" = #{right}|
  end

  defp comparison(left, op, right, {:index, _properties}) do
    "#{left} OPERATOR(ag_catalog.#{op}) #{right}"
  end

  defp comparison(left, op, right, _source), do: "#{left} #{op} #{right}"

  defp index_string(operand), do: "((#{operand})::text::jsonb #>> '{}')"

  # Property ref on the matched `n` node: identifier-validate + backtick-quote.
  # Mandatory — a bare `n.count` (Cypher keyword colliding with the `count()`
  # aggregate) mis-parses in AGE as a syntax error at the following operator
  # (live probe). Mirrors the SET-side expr translator (`AshAge.Cypher.Expr`).
  # `validate_identifier!/1` raises on a malformed name, which is correct here:
  # the name came from a compiled resource attribute, so a failure is a
  # programmer error, not a user input to redact.
  defp prop_ref(attr, query, :vertex) do
    "n.`#{validated_property(query, attr)}`"
  end

  defp prop_ref(attr, _query, {:index, properties}),
    do: index_property(Map.fetch!(properties, attr.name))

  defp prop_ref(attr, query, props) when is_map(props) do
    key = validated_property(query, attr)
    if Map.has_key?(props, key), do: "$#{key}", else: "null"
  end

  defp attr_type(%{type: type}), do: type
  defp attr_type(_attr), do: nil

  defp attr_constraints(%{constraints: constraints}) when is_list(constraints), do: constraints
  defp attr_constraints(_attr), do: []

  # The stored form of a binary-storage value is `$age64$` + base64, and base64
  # is NOT byte-order-preserving — a range comparison on the stored form returns
  # silently wrong results. Reject it as unsupported (structural error, no value).
  defp validated_property(query, attr) do
    AshAge.Migration.validate_identifier!(Info.reference_property(query.resource, attr))
  end

  defp rangeable(_attr, operator)
       when operator in [Ash.Query.Operator.Eq, Ash.Query.Operator.NotEq],
       do: :ok

  defp rangeable(attr, operator) do
    if Cast.binary_storage?(attr_type(attr), attr_constraints(attr)) do
      {:error, UnsupportedFilter.exception(operator: operator, field: attr.name)}
    else
      :ok
    end
  end

  defp unsupported_shape(%mod{left: %Ash.Query.Ref{attribute: %{name: name}}}), do: {mod, name}

  defp unsupported_shape(%mod{left: %Ash.Query.Ref{attribute: name}}) when is_atom(name),
    do: {mod, name}

  defp unsupported_shape(%mod{}), do: {mod, nil}
  defp unsupported_shape(_other), do: {:unsupported_expression, nil}
end
