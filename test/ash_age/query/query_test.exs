# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.QueryTest do
  use ExUnit.Case, async: true

  alias Ash.Error.Query.{InvalidLimit, InvalidOffset}
  alias AshAge.Query

  defp query(fields \\ []) do
    struct(%Query{graph: :g, label: :Person, repo: __MODULE__}, fields)
  end

  describe "aggregate_cypher/2" do
    test "uses one projection over the sorted slice for compatible aggregates" do
      sliced = query(sort: [age: :desc], offset: 2, limit: 3)

      assert {cypher, %{}, [{"agg0", :agtype}, {"agg1", :agtype}]} =
               Query.aggregate_cypher(sliced, ["count(n)", "min(n.`age`)"])

      assert cypher ==
               "MATCH (n:Person) WITH n ORDER BY n.`age` DESC SKIP 2 LIMIT 3 " <>
                 "RETURN count(n) AS agg0, min(n.`age`) AS agg1"
    end

    test "exists probes the first row after the offset and honors a zero limit" do
      positive = query(sort: [age: :desc], offset: 2, limit: 5)

      assert {"MATCH (n:Person) RETURN true AS agg0 SKIP 2 LIMIT 1", %{}, [{"agg0", :agtype}]} =
               Query.aggregate_cypher(positive, :exists)

      assert {"MATCH (n:Person) RETURN true AS agg0 LIMIT 0", %{}, [{"agg0", :agtype}]} =
               Query.aggregate_cypher(query(limit: 0), :exists)
    end
  end

  describe "to_cypher/1" do
    test "builds a MATCH ... RETURN for a bare query" do
      {cypher, params} = Query.to_cypher(query())
      assert cypher == "MATCH (n:Person) RETURN n"
      assert params == %{}
    end

    test "renders a preset WHERE filter clause" do
      {cypher, _} = Query.to_cypher(query(filters: ["n.age > $param1"]))
      assert cypher == "MATCH (n:Person) WHERE n.age > $param1 RETURN n"
    end

    test "renders ORDER BY with direction" do
      {cypher, _} = Query.to_cypher(query(sort: [{:name, :asc}, {:age, :desc}]))
      assert cypher =~ "ORDER BY n.`name` ASC, n.`age` DESC"
    end

    test "ranks nulls before comparing a property's value and the next sort field" do
      {cypher, _} = Query.to_cypher(query(sort: [count: :desc_nils_last, name: :asc_nils_first]))

      assert cypher =~
               "ORDER BY CASE WHEN n.`count` IS NULL THEN 1 ELSE 0 END, n.`count` DESC, " <>
                 "CASE WHEN n.`name` IS NULL THEN 0 ELSE 1 END, n.`name` ASC"
    end

    test "renders SKIP and LIMIT for integer offset/limit" do
      {cypher, _} = Query.to_cypher(query(offset: 5, limit: 10))
      assert cypher =~ "SKIP 5"
      assert cypher =~ "LIMIT 10"
    end

    # Defense-in-depth: label feeds the cypher body; a non-identifier could
    # inject Cypher or break dollar-quoting.
    test "rejects a non-identifier label" do
      assert_raise ArgumentError, ~r/invalid AGE identifier/, fn ->
        Query.to_cypher(query(label: "Person) DETACH DELETE (n"))
      end
    end

    test "rejects a non-identifier sort field" do
      assert_raise ArgumentError, ~r/invalid AGE identifier/, fn ->
        Query.to_cypher(query(sort: [{:"name; DROP", :asc}]))
      end
    end

    test "rejects a non-integer limit" do
      assert_raise InvalidLimit, ":redacted is not a valid limit", fn ->
        Query.to_cypher(query(limit: "10; MATCH (x) DETACH DELETE x"))
      end
    end

    test "rejects a non-integer offset" do
      assert_raise InvalidOffset, ":redacted is not a valid offset", fn ->
        Query.to_cypher(query(offset: "5 OR 1=1"))
      end
    end

    test "rejects a negative limit" do
      assert_raise InvalidLimit, ":redacted is not a valid limit", fn ->
        Query.to_cypher(query(limit: -1))
      end
    end
  end

  describe "add_param/2" do
    test "assigns sequential $paramN references" do
      {q1, ref1} = Query.add_param(query(), "a")
      {q2, ref2} = Query.add_param(q1, "b")

      assert ref1 == "$param1"
      assert ref2 == "$param2"
      assert q2.params == %{"param1" => "a", "param2" => "b"}
    end

    test "skips a $paramN key already taken (no clobber on the seeded scoping path)" do
      # On update/destroy, changeset_where seeds the params map with SET/match
      # keys before translating changeset.filter. If a seeded key is literally
      # `param2` (e.g. an attribute named `param2`), the counter lands on it and
      # must SKIP, not overwrite the seeded value with the filter-scoping param.
      seeded = %{query() | params: %{"param2" => "seeded"}}
      {q, ref} = Query.add_param(seeded, "new")

      assert ref == "$param3"
      assert q.params == %{"param2" => "seeded", "param3" => "new"}
    end
  end

  test "returns the deleted vertices after scoping the sorted slice" do
    scoped = query(sort: [name: :desc], offset: 1, limit: 2)
    {cypher, params} = Query.delete_cypher(scoped, :Person, true)

    assert cypher ==
             "MATCH (n:Person) WITH n ORDER BY n.`name` DESC SKIP 1 LIMIT 2 DETACH DELETE n RETURN n"

    assert params == %{}
  end

  describe "update_cypher/3" do
    test "a sorted+limited query emits ORDER BY before LIMIT (deterministic slice)" do
      q = query(sort: [{:count, :desc}], limit: 2)
      {cypher, _} = Query.update_cypher(q, :Person, "n.`name` = $name")

      assert cypher =~ "WITH n ORDER BY n.`count` DESC, id(n) LIMIT 2"
      assert cypher =~ "SET n.`name` = $name"
    end

    test "a limited update without a sort orders the same slice for check and write" do
      q = query(limit: 5)
      {cypher, _} = Query.update_cypher(q, :Person, "n.`name` = $name")
      {check, _} = Query.duplicate_pk_cypher(q, :Person, [:id])

      assert cypher =~ "WITH n ORDER BY id(n) LIMIT 5"
      assert check =~ "WITH n ORDER BY id(n) LIMIT 5"
    end

    test "a sorted+limited+offset query emits ORDER BY between SKIP and LIMIT" do
      q = query(sort: [{:count, :asc}], offset: 3, limit: 2)
      {cypher, _} = Query.update_cypher(q, :Person, "n.`name` = $name")
      assert cypher =~ "WITH n ORDER BY n.`count` ASC, id(n) SKIP 3 LIMIT 2"
    end

    test "an unbounded query (no limit/offset) is a plain SET ... RETURN" do
      {cypher, _} = Query.update_cypher(query(), :Person, "n.`name` = $name")
      assert cypher == "MATCH (n:Person) SET n.`name` = $name RETURN n"
    end
  end
end
