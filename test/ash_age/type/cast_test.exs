# SPDX-FileCopyrightText: 2025-2026 BaseLabs Holdings LLC
# SPDX-License-Identifier: MIT

defmodule AshAge.Type.CastTest do
  use ExUnit.Case, async: true

  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Invalid.InvalidStoredData
  alias AshAge.Type.{Cast, Vertex}

  defp vertex(props, id \\ nil), do: %Vertex{id: id, label: "L", properties: props}

  defmodule Phase do
    use Ash.Type.Enum, values: [:open, :closed]
  end

  defmodule StrictString do
    use Ash.Type

    @impl true
    def storage_type(_constraints), do: :string

    @impl true
    def cast_input(value, _constraints), do: {:ok, value}

    @impl true
    def cast_stored("valid", _constraints), do: {:ok, "valid"}

    @impl true
    def dump_to_native("valid", _constraints), do: {:ok, "valid"}
  end

  test "dumps and loads enum and UUID values, retaining their stored strings" do
    uuid = "11111111-1111-4111-8111-111111111111"

    assert Cast.serialize_value(:open, Phase) == "open"
    assert Cast.coerce_value("open", Phase) == :open
    assert Cast.serialize_value(uuid, :uuid) == uuid
    assert Cast.coerce_value(uuid, :uuid) == uuid
  end

  test "dumps and loads constrained composite types through their nested codecs" do
    spec = {Ash.Type.Map, fields: [phase: [type: Phase, constraints: []]]}
    wire = Cast.serialize_value(%{phase: :open}, spec)

    assert wire == %{phase: "open"}
    assert Cast.coerce_value(%{"phase" => "open"}, spec) == %{phase: :open}
  end

  test "conversion errors omit property values" do
    dump_error =
      assert_raise InvalidAttribute, ~r/could not dump graph property/, fn ->
        Cast.serialize_value("invalid integer", :integer)
      end

    load_error =
      assert_raise InvalidStoredData, ~r/Invalid stored data for graph property/, fn ->
        Cast.coerce_value("unrecognized phase", Phase)
      end

    refute Exception.message(dump_error) =~ "invalid integer"
    refute Exception.message(load_error) =~ "unrecognized phase"
  end

  test "conversion errors remove callback arguments from the stacktrace" do
    assert_redacted_failure(
      &StrictString.dump_to_native/2,
      &Cast.serialize_value/2,
      InvalidAttribute
    )

    assert_redacted_failure(&StrictString.cast_stored/2, &Cast.coerce_value/2, InvalidStoredData)
  end

  defp assert_redacted_failure(callback, convert, error_type) do
    value = "invalid property"

    assert {%FunctionClauseError{}, [{StrictString, _, [^value, []], _} | _]} =
             capture_failure(fn -> callback.(value, []) end)

    assert {%{__struct__: ^error_type} = error, trace} =
             capture_failure(fn -> convert.(value, {StrictString, []}) end)

    assert Enum.all?(trace, fn {_module, _function, arity, _location} -> is_integer(arity) end)
    refute Exception.message(error) =~ value
  end

  defp capture_failure(fun) do
    fun.()
    flunk("expected the property conversion to fail")
  rescue
    error in [FunctionClauseError, InvalidAttribute, InvalidStoredData] ->
      {error, __STACKTRACE__}
  end

  describe "vertex_to_resource_attrs/3" do
    test "maps known properties to attribute names" do
      attr_map = %{"name" => :name, "age" => :age}
      types = %{name: :string, age: :integer}

      attrs =
        Cast.vertex_to_resource_attrs(vertex(%{"name" => "Ada", "age" => 36}), attr_map, types)

      assert attrs == %{name: "Ada", age: 36}
    end

    test "preserves a UUID id from properties and does not overwrite it with the vertex id" do
      attr_map = %{"id" => :id}
      types = %{id: :uuid}
      uuid = "11111111-1111-1111-1111-111111111111"

      attrs =
        Cast.vertex_to_resource_attrs(
          vertex(%{"id" => uuid}, 844_424_930_131_969),
          attr_map,
          types
        )

      assert attrs.id == uuid
    end

    test "falls back to the vertex id when properties carry no id" do
      attrs = Cast.vertex_to_resource_attrs(vertex(%{}, 42), %{"id" => :id}, %{id: :integer})
      assert attrs == %{id: 42}
    end

    test "ignores stored properties excluded from the persisted attribute map" do
      attrs =
        Cast.vertex_to_resource_attrs(
          vertex(%{"name" => "Ada", "private_note" => "old property"}, 42),
          %{"name" => :name},
          %{name: :string, private_note: :string, id: :integer}
        )

      assert attrs == %{name: "Ada"}
    end

    test "coerces ISO8601 strings to Date/DateTime by attribute type" do
      attr_map = %{"dob" => :dob, "seen" => :seen}
      types = %{dob: :date, seen: :utc_datetime}

      attrs =
        Cast.vertex_to_resource_attrs(
          vertex(%{"dob" => "2000-01-01", "seen" => "2026-06-30T12:00:00Z"}),
          attr_map,
          types
        )

      assert attrs.dob == ~D[2000-01-01]
      assert attrs.seen == ~U[2026-06-30 12:00:00Z]
    end

    test "returns an empty map for non-vertex input" do
      assert Cast.vertex_to_resource_attrs(:not_a_vertex, %{}, %{}) == %{}
    end

    test "decodes a tagged base64 string back to bytes for a :binary attribute" do
      raw = <<0, 255, 16, 128, 1>>

      attrs =
        Cast.vertex_to_resource_attrs(
          vertex(%{"payload" => "$age64$" <> Base.encode64(raw)}),
          %{"payload" => :payload},
          %{payload: :binary}
        )

      assert attrs.payload == raw
    end

    test "decodes for the Ash.Type.Binary module type form too" do
      raw = <<9, 9, 9>>

      attrs =
        Cast.vertex_to_resource_attrs(
          vertex(%{"b" => "$age64$" <> Base.encode64(raw)}),
          %{"b" => :b},
          %{b: Ash.Type.Binary}
        )

      assert attrs.b == raw
    end

    test "round-trips through encode_binary/1" do
      raw = <<7, 8, 9, 255, 0>>

      attrs =
        Cast.vertex_to_resource_attrs(
          vertex(%{"payload" => Cast.encode_binary(raw)}),
          %{"payload" => :payload},
          %{payload: :binary}
        )

      assert attrs.payload == raw
    end

    test "leaves an UNTAGGED valid-base64 :binary value as-is (no false-decode of legacy/external data)" do
      # A value that is syntactically valid base64 but was NOT written by ash_age
      # (no "$age64$" tag) must pass through unchanged — never guess-decoded.
      legacy = Base.encode64(<<1, 2, 3>>)

      attrs =
        Cast.vertex_to_resource_attrs(
          vertex(%{"payload" => legacy}),
          %{"payload" => :payload},
          %{payload: :binary}
        )

      assert attrs.payload == legacy
    end

    test "leaves a non-base64 :binary value as-is (legacy-data safety)" do
      attrs =
        Cast.vertex_to_resource_attrs(
          vertex(%{"payload" => "not base64 !!!"}),
          %{"payload" => :payload},
          %{payload: :binary}
        )

      assert attrs.payload == "not base64 !!!"
    end
  end

  describe "coerce_value/2 tag-prefix gating" do
    test "a $age64$-prefixed string on a NON-binary type returns verbatim (never guess-decoded)" do
      literal = "$age64$" <> Base.encode64("x")
      assert Cast.coerce_value(literal, :string) == literal
      assert Cast.coerce_value(literal, Ash.Type.String) == literal
    end

    test "a tagged value with corrupt base64 on a binary type returns as stored" do
      corrupt = "$age64$not-valid!!!"
      assert Cast.coerce_value(corrupt, Ash.Type.Binary) == corrupt
    end
  end

  describe "binary_storage?/2" do
    test "true for :binary, Ash.Type.Binary, and binary-storage wrappers" do
      assert Cast.binary_storage?(:binary)
      assert Cast.binary_storage?(Ash.Type.Binary)
      # storage_type resolution, not literal-list membership
      assert Cast.binary_storage?(Ash.Type.UrlEncodedBinary)
    end

    test "resolves Ash.Type.NewType wrappers to their subtype's storage" do
      defmodule WrappedBinary do
        use Ash.Type.NewType, subtype_of: :binary
      end

      assert Cast.binary_storage?(WrappedBinary)
    end

    test "false for nil, non-binary types, non-type atoms, and arrays" do
      refute Cast.binary_storage?(nil)
      refute Cast.binary_storage?(:string)
      refute Cast.binary_storage?(Ash.Type.String)
      refute Cast.binary_storage?(:not_a_type_at_all)
      refute Cast.binary_storage?({:array, Ash.Type.Binary})
    end
  end

  describe "serialize_value/2 (moved from DataLayer)" do
    test "tags binary-storage values, passes strings through" do
      raw = <<0, 255, 1>>
      assert "$age64$" <> _ = Cast.serialize_value(raw, Ash.Type.Binary)
      assert Cast.serialize_value("plain", Ash.Type.String) == "plain"
      assert Cast.serialize_value("plain", nil) == "plain"
    end

    test "tags values of binary-storage wrapper types (UrlEncodedBinary)" do
      raw = <<0, 255, 1>>
      tagged = Cast.serialize_value(raw, Ash.Type.UrlEncodedBinary)
      assert "$age64$" <> _ = tagged
      # and the decode gate accepts the same predicate
      assert Cast.coerce_value(tagged, Ash.Type.UrlEncodedBinary) == raw
    end

    test "dates serialize to ISO8601 (unchanged behavior)" do
      assert Cast.serialize_value(~D[2026-07-02], Ash.Type.Date) == "2026-07-02"
    end
  end

  describe "storage-class resolution for date/datetime coercion (NewType wrappers)" do
    defmodule WrappedDate do
      use Ash.Type.NewType, subtype_of: :date
    end

    defmodule WrappedUtc do
      use Ash.Type.NewType, subtype_of: :utc_datetime
    end

    defmodule WrappedNaive do
      use Ash.Type.NewType, subtype_of: :naive_datetime
    end

    test "coerces ISO strings for NewType wrappers over date/datetime, like builtins" do
      assert Cast.coerce_value("2020-01-02", WrappedDate) == ~D[2020-01-02]
      assert Cast.coerce_value("2026-06-30T12:00:00Z", WrappedUtc) == ~U[2026-06-30 12:00:00Z]
      assert Cast.coerce_value("2026-06-30T12:00:00", WrappedNaive) == ~N[2026-06-30 12:00:00]
    end

    test "coerces values using built-in Ash aliases and modules" do
      assert Cast.coerce_value("2020-01-02", :date) == ~D[2020-01-02]
      assert Cast.coerce_value("2020-01-02", Ash.Type.Date) == ~D[2020-01-02]

      assert Cast.coerce_value("2026-06-30T12:00:00Z", :utc_datetime_usec) ==
               ~U[2026-06-30 12:00:00.000000Z]

      assert Cast.coerce_value("2026-06-30T12:00:00", Ash.Type.NaiveDatetime) ==
               ~N[2026-06-30 12:00:00]
    end

    test "serialize -> coerce round-trips a NewType-date value" do
      iso = Cast.serialize_value(~D[2020-01-02], WrappedDate)
      assert iso == "2020-01-02"
      assert Cast.coerce_value(iso, WrappedDate) == ~D[2020-01-02]
    end

    test "a date-SHAPED string on a non-date type stays a string" do
      assert Cast.coerce_value("2020-01-02", :string) == "2020-01-02"
      assert Cast.coerce_value("2020-01-02", nil) == "2020-01-02"
    end
  end

  describe "constraints threading ({type, constraints} specs)" do
    defmodule ConstraintsBin do
      # The encoder and verifier both resolve storage using the instance constraints.
      use Ash.Type

      @impl true
      def storage_type(constraints), do: if(constraints[:bin], do: :binary, else: :string)

      @impl true
      def cast_input(value, _), do: {:ok, value}

      @impl true
      def cast_stored(value, _), do: {:ok, value}

      @impl true
      def dump_to_native(value, _), do: {:ok, value}
    end

    test "storage_class/binary_storage? honor constraints" do
      assert Cast.storage_class(ConstraintsBin, bin: true) == :binary
      assert Cast.storage_class(ConstraintsBin, []) == :string
      assert Cast.binary_storage?(ConstraintsBin, bin: true)
      refute Cast.binary_storage?(ConstraintsBin, [])
    end

    test "serialize/coerce accept a {type, constraints} spec and honor it" do
      raw = <<0, 255, 5>>

      tagged = Cast.serialize_value(raw, {ConstraintsBin, [bin: true]})
      assert "$age64$" <> _ = tagged
      assert Cast.coerce_value(tagged, {ConstraintsBin, [bin: true]}) == raw

      # the SAME type without the constraint stores as string: no tag, no decode
      assert Cast.serialize_value("plain", {ConstraintsBin, []}) == "plain"
      assert Cast.coerce_value(tagged, {ConstraintsBin, []}) == tagged
    end

    test "bare types, nil, and array types are not mistaken for specs" do
      assert "$age64$" <> _ = Cast.serialize_value(<<0, 255>>, Ash.Type.Binary)
      assert Cast.serialize_value("plain", nil) == "plain"
      # {:array, type}'s second element is a type, never a keyword list — it
      # must resolve as a bare (non-binary-storage) type, not as a spec tuple
      refute Cast.binary_storage?({:array, Ash.Type.Binary})
      assert Cast.serialize_value(["x"], {:array, :binary}) == [Cast.encode_binary("x")]
      assert Cast.coerce_value([Cast.encode_binary("x")], {:array, :binary}) == ["x"]
    end

    test "date specs coerce with constraints carried" do
      assert Cast.coerce_value("2020-01-02", {Ash.Type.Date, []}) == ~D[2020-01-02]
    end
  end
end
