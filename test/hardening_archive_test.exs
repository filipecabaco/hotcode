defmodule Hotcode.HardeningArchiveTest do
  @moduledoc """
  Regression tests for the archive and beam-parsing findings of the security review: the tar
  reader on unauthenticated bytes (Y1), the `Attr` chunk decoding in `Hotcode.Hash` and the
  order of the checks in `Hotcode.Bundle.unpack/1` (Y2), the literal-table cap in
  `Hotcode.Shadow` (Y2).
  """
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Archive, Bundle, Envelope, Hash}

  setup_all do
    bundles()
    :ok
  end

  # -- hand-made tar entries (the reviewers' PoC, poc/tar_craft.exs) -----------------------------

  defp tar_header(name, size, type) do
    name = name |> String.pad_trailing(100, <<0>>) |> binary_part(0, 100)

    fields =
      name <>
        oct(0o644, 8) <>
        oct(0, 8) <>
        oct(0, 8) <>
        oct(size, 12) <>
        oct(0, 12) <>
        "        " <>
        type <>
        :binary.copy(<<0>>, 100) <>
        "ustar\0" <>
        "00" <>
        :binary.copy(<<0>>, 64) <>
        oct(0, 8) <> oct(0, 8) <> :binary.copy(<<0>>, 155) <> :binary.copy(<<0>>, 12)

    sum = for <<b <- fields>>, reduce: 0, do: (acc -> acc + b)
    <<pre::binary-size(148), _::binary-size(8), post::binary>> = fields
    pre <> String.pad_leading(Integer.to_string(sum, 8), 6, "0") <> <<0, ?\s>> <> post
  end

  defp oct(n, w), do: String.pad_leading(Integer.to_string(n, 8), w - 1, "0") <> <<0>>
  defp pad(bin), do: bin <> :binary.copy(<<0>>, rem(512 - rem(byte_size(bin), 512), 512))

  defp tar_entry(name, data, type \\ "0"),
    do: tar_header(name, byte_size(data), type) <> pad(data)

  defp pax_entry(long_name, data) do
    body = " path=#{long_name}\n"
    len = Enum.find(1..20, &(String.length(Integer.to_string(byte_size(body) + &1)) == &1))
    rec = "#{byte_size(body) + len}#{body}"
    tar_entry("PaxHeader", rec, "x") <> tar_entry("x", data)
  end

  defp tgz(entries), do: :zlib.gzip([entries, :binary.copy(<<0>>, 1024)])

  defp erl_tar(files) do
    tmp = Path.join(System.tmp_dir!(), "hc_y_#{System.unique_integer([:positive])}.tgz")
    :ok = :erl_tar.create(String.to_charlist(tmp), files, [:compressed])
    bin = File.read!(tmp)
    File.rm(tmp)
    bin
  end

  # peak VM memory above the start while `fun` runs in a task
  defp peak_memory(fun) do
    base = :erlang.memory(:total)
    task = Task.async(fun)
    sample(task, base, base)
  end

  defp sample(task, base, peak) do
    case Task.yield(task, 5) do
      {:ok, result} -> {result, max(peak, :erlang.memory(:total)) - base}
      nil -> sample(task, base, max(peak, :erlang.memory(:total)))
    end
  end

  describe "Y1: the archive reader" do
    test "a pax long-name record is refused without expanding it" do
      # 10 names of 3 MB each: :erl_tar turned these into 16-byte-per-character charlists
      # (about 1.5 GB) from a 30 KB envelope
      bomb =
        tgz(
          [tar_entry("statement.json", "{}"), tar_entry("signatures.json", "[]")] ++
            for(i <- 1..10, do: pax_entry("n#{i}" <> String.duplicate("a", 3_000_000), ""))
        )

      assert byte_size(bomb) < 100_000
      {result, grown} = peak_memory(fn -> Archive.extract(bomb) end)
      assert {:error, {:bad_archive, {:entry_type, "x"}}} = result
      assert grown < 200 * 1024 * 1024

      {described, grown} = peak_memory(fn -> Envelope.describe(bomb) end)
      assert described == {:error, :unreadable_envelope}
      assert grown < 200 * 1024 * 1024
    end

    test "GNU long names, links, directories and other entry types are refused" do
      for type <- ["L", "K", "1", "2", "5", "g", "S"] do
        assert {:error, {:bad_archive, {:entry_type, ^type}}} =
                 Archive.extract(tgz([tar_entry("a", "x", type)]))
      end
    end

    test "more than 4096 entries are refused" do
      many = tgz(for i <- 1..4097, do: tar_entry("f#{i}", ""))
      assert {:error, {:bad_archive, :too_many_entries}} = Archive.extract(many)
      assert {:ok, files} = Archive.extract(tgz(for i <- 1..4096, do: tar_entry("f#{i}", "")))
      assert map_size(files) == 4096
    end

    test "a name twice, an absolute path, `..` and unusual characters are refused" do
      dup = tgz([tar_entry("statement.json", "{}"), tar_entry("statement.json", "{\"x\":1}")])
      assert {:error, {:bad_archive, {:duplicate, "statement.json"}}} = Archive.extract(dup)

      for name <- ["/etc/passwd", "../x", "a/../b", "a//b", "a/./b", "a b", "a\\b", "é"] do
        assert {:error, {:bad_archive, {:bad_name, _}}} =
                 Archive.extract(tgz([tar_entry(name, "x")])),
               "accepted #{inspect(name)}"
      end
    end

    test "a wrong header checksum, a size past the end, and a non-ustar header are refused" do
      <<pre::binary-size(148), _::binary-size(8), post::binary>> = tar_header("a", 1, "0")
      bad_sum = pre <> "0000000\0" <> post
      assert {:error, {:bad_archive, :checksum}} = Archive.extract(tgz([pad(bad_sum)]))

      truncated = :zlib.gzip(tar_header("a", 4096, "0") <> "short")
      assert {:error, {:bad_archive, :truncated}} = Archive.extract(truncated)

      <<a::binary-size(257), _::binary-size(6), b::binary>> = tar_header("a", 0, "0")
      assert {:error, {:bad_archive, _}} = Archive.extract(tgz([a <> "nope\0\0" <> b]))
    end

    test "contents come back as sub-binaries of the inflated tar" do
      {:ok, %{"a" => a}} = Archive.extract(Archive.pack([{"a", :binary.copy("x", 100_000)}]))
      assert :binary.referenced_byte_size(a) > byte_size(a)
    end

    test "what pack/1 writes, :erl_tar reads, and the reverse" do
      files = [{"manifest.json", "{}"}, {"ebin/Elixir.A.beam", "beam"}, {"x", ""}]
      packed = Archive.pack(files)
      assert {:ok, Map.new(files)} == Archive.extract(packed)

      {:ok, read} = :erl_tar.extract({:binary, packed}, [:memory, :compressed])
      assert Map.new(read, fn {n, d} -> {to_string(n), d} end) == Map.new(files)

      old = erl_tar(Enum.map(files, fn {n, d} -> {String.to_charlist(n), d} end))
      assert {:ok, Map.new(files)} == Archive.extract(old)
    end

    test "a name over 100 bytes is packed with the ustar prefix field and reads back" do
      long = "ebin/" <> String.duplicate("A", 94) <> ".beam"
      assert byte_size(long) > 100
      assert {:ok, %{^long => "b"}} = Archive.extract(Archive.pack([{long, "b"}]))

      assert_raise ArgumentError, fn -> Archive.pack([{String.duplicate("a", 101), ""}]) end
      assert_raise ArgumentError, fn -> Archive.pack([{"../x", ""}]) end
    end

    test "envelopes and bundles built before this change still read" do
      {:ok, files} = Archive.extract(bundles().v1)
      old_bundle = erl_tar(Enum.map(files, fn {n, d} -> {String.to_charlist(n), d} end))
      assert {:ok, %Bundle{version: "1"}} = Bundle.unpack(old_bundle)
    end

    test "Envelope.unpack refuses an envelope above max_envelope_bytes, for every caller" do
      env = signed(:v1, %{})
      assert {:ok, _} = Envelope.unpack(env)

      Application.put_env(:hotcode, :max_envelope_bytes, byte_size(env) - 1)
      on_exit(fn -> Application.delete_env(:hotcode, :max_envelope_bytes) end)

      assert {:error, :too_large} = Envelope.unpack(env)
      assert {:error, :unreadable_envelope} = Envelope.describe(env)
    end
  end

  # -- beams with a hand-made Attr chunk ---------------------------------------------------------

  defp beam do
    case :persistent_term.get({__MODULE__, :beam}, nil) do
      nil ->
        {:module, _, bin, _} =
          defmodule HardeningAttrFixture do
            @moduledoc false
            def hi, do: :ok
          end

        :persistent_term.put({__MODULE__, :beam}, bin)
        bin

      bin ->
        bin
    end
  end

  defp with_attr(bin, attr) do
    {:ok, _mod, chunks} = :beam_lib.all_chunks(bin)

    {:ok, out} =
      chunks
      |> Enum.map(fn
        {~c"Attr", _} -> {~c"Attr", attr}
        other -> other
      end)
      |> :beam_lib.build_module()

    out
  end

  # SMALL_TUPLE_EXT {Key, Value} with SMALL_ATOM_UTF8_EXT atoms, built by hand so that the
  # test process does not create the atoms itself
  defp atom_ext(name), do: <<119, byte_size(name), name::binary>>
  defp pair_ext(key, value_ext), do: <<104, 2>> <> atom_ext(key) <> value_ext

  defp list_ext(elements),
    do: IO.iodata_to_binary([<<131, 108, length(elements)::32>>, elements, <<106>>])

  defp fresh(tag), do: "hc_y_#{tag}_#{System.unique_integer([:positive])}"

  defp exists?(name) do
    _ = String.to_existing_atom(name)
    true
  rescue
    ArgumentError -> false
  end

  # what Hash.code computed before this change, for a beam whose atoms all exist
  defp old_code_digest(bin) do
    {:ok, _mod, chunks} = :beam_lib.all_chunks(bin)

    chunks
    |> Enum.filter(fn {id, _} ->
      id in [
        ~c"AtU8",
        ~c"Atom",
        ~c"Code",
        ~c"StrT",
        ~c"ImpT",
        ~c"ExpT",
        ~c"LitT",
        ~c"FunT",
        ~c"Attr"
      ]
    end)
    |> Enum.map(fn
      {~c"Attr", data} ->
        {~c"Attr",
         data
         |> :erlang.binary_to_term()
         |> Enum.reject(fn {k, _} -> k == :external_resource end)
         |> :erlang.term_to_binary()}

      other ->
        other
    end)
    |> Enum.sort()
    |> Enum.map(fn {id, data} -> [id, <<byte_size(data)::32>>, data] end)
    |> Hash.sha256()
  end

  defp raw_digest(bin) do
    {:ok, _mod, chunks} = :beam_lib.all_chunks(bin)

    chunks
    |> Enum.filter(fn {id, _} ->
      id in [
        ~c"AtU8",
        ~c"Atom",
        ~c"Code",
        ~c"StrT",
        ~c"ImpT",
        ~c"ExpT",
        ~c"LitT",
        ~c"FunT",
        ~c"Attr"
      ]
    end)
    |> Enum.sort()
    |> Enum.map(fn {id, data} -> [id, <<byte_size(data)::32>>, data] end)
    |> Hash.sha256()
  end

  defp bundle_of(beam, manifest_modules) do
    {:ok, mod} = beam |> :beam_lib.info() |> Keyword.fetch(:module)

    Archive.pack([
      {"manifest.json", Hotcode.JSON.encode!(%{"version" => "x", "modules" => manifest_modules})},
      {"ebin/#{mod}.beam", beam}
    ])
  end

  describe "Y2: Hash.code decodes nothing unsafe" do
    test "an Attr chunk naming 50_000 new atoms creates none of them" do
      names = for i <- 1..50_000, do: "hc_y_bomb_#{i}"
      evil = with_attr(beam(), list_ext(Enum.map(names, &pair_ext(&1, <<106>>))))

      before = :erlang.system_info(:atom_count)
      digest = Hash.code(evil)
      assert String.length(digest) == 64
      assert :erlang.system_info(:atom_count) - before < 100
      refute exists?("hc_y_bomb_1")
    end

    test "a compressed term in the Attr chunk is hashed as raw bytes, never inflated" do
      zbomb = :erlang.term_to_binary([{:pad, :binary.copy(<<0>>, 64 * 1_048_576)}], compressed: 9)
      assert byte_size(zbomb) < 200_000
      evil = with_attr(beam(), zbomb)

      {digest, grown} = peak_memory(fn -> Hash.code(evil) end)
      assert digest == raw_digest(evil)
      assert grown < 32 * 1_048_576
    end

    test "the digest of a beam whose atoms exist is the one earlier versions computed" do
      for mod <- [Hotcode.Hash, Hotcode.Bundle, Hotcode.Loader, Hotcode.Store, Jason] do
        {^mod, bin, _} = :code.get_object_code(mod)
        assert Hash.code(bin) == old_code_digest(bin), inspect(mod)
      end

      with_resource =
        with_attr(
          beam(),
          :erlang.term_to_binary(
            vsn: [1],
            external_resource: ["/home/a/x"],
            my_attr: [:ok]
          )
        )

      assert Hash.code(with_resource) == old_code_digest(with_resource)
    end

    test "a legitimate attribute naming an atom this VM lacks gets the same digest as on a VM that has it" do
      name = fresh("attr")

      attr =
        list_ext([
          # [1] is a STRING_EXT, as term_to_binary writes it
          pair_ext("vsn", <<107, 1::16, 1>>),
          pair_ext("external_resource", <<108, 1::32, 109, 3::32, "/a/", 106>>),
          pair_ext("my_attr", <<108, 1::32>> <> atom_ext(name) <> <<106>>)
        ])

      bin = with_attr(beam(), attr)

      # the node: the atom does not exist, and checking the patch must not create it
      on_node = Hash.code(bin)
      refute exists?(name)

      # the builder: it compiled the module, so the atom exists
      _ = String.to_atom(name)
      assert Hash.code(bin) == on_node
      assert on_node == old_code_digest(bin)
    end

    test "a bundle whose manifest does not list its beams is refused before any beam is parsed" do
      bin = beam()
      {:ok, mod} = bin |> :beam_lib.info() |> Keyword.fetch(:module)
      garbage = "FOR1" <> :binary.copy(<<0>>, 64)

      bundle =
        Archive.pack([
          {"manifest.json",
           Hotcode.JSON.encode!(%{"version" => "x", "modules" => %{"Elixir.Other" => "00"}})},
          {"ebin/#{mod}.beam", garbage}
        ])

      assert {:error, :manifest_mismatch} = Bundle.unpack(bundle)

      # the same set of names, a matching digest: unpacks
      good = bundle_of(bin, %{Atom.to_string(mod) => Hash.code(bin)})
      assert {:ok, %Bundle{}} = Bundle.unpack(good)
    end

    test "a gzip-compressed beam is refused (beam_lib would inflate it without a limit)" do
      bin = beam()
      {:ok, mod} = bin |> :beam_lib.info() |> Keyword.fetch(:module)
      bundle = bundle_of(:zlib.gzip(bin), %{Atom.to_string(mod) => Hash.code(bin)})
      assert {:error, {:bad_beam, _}} = Bundle.unpack(bundle)
    end

    test "Envelope.describe of an unsigned envelope with an atom bomb creates no atom" do
      names = for i <- 1..20_000, do: "hc_y_describe_#{i}"
      evil = with_attr(beam(), list_ext(Enum.map(names, &pair_ext(&1, <<106>>))))
      {:ok, mod} = evil |> :beam_lib.info() |> Keyword.fetch(:module)
      bundle = bundle_of(evil, %{Atom.to_string(mod) => Hash.code(evil)})

      env =
        Archive.pack([
          {"bundle.tgz", bundle},
          {"statement.json", ~s({"v":1,"type":"deploy","version":"x"})},
          {"signatures.json", "[]"}
        ])

      before = :erlang.system_info(:atom_count)
      assert {:ok, %{replaces: [_]}} = Envelope.describe(env)
      assert :erlang.system_info(:atom_count) - before < 100
      refute exists?("hc_y_describe_1")
    end
  end

  describe "Y2: Shadow caps the inflated literal table" do
    test "a literal table that inflates past 16 MB is not shadowed" do
      bin = beam()
      {:ok, mod, chunks} = :beam_lib.all_chunks(bin)
      term = :erlang.term_to_binary(:binary.copy(<<0>>, 20 * 1_048_576))
      table = <<1::32, byte_size(term)::32, term::binary>>
      # the declared size is small: only the inflation itself can tell
      litt = <<16::32, :zlib.compress(table)::binary>>

      chunks =
        if List.keymember?(chunks, ~c"LitT", 0),
          do: List.keyreplace(chunks, ~c"LitT", 0, {~c"LitT", litt}),
          else: chunks ++ [{~c"LitT", litt}]

      {:ok, evil} = :beam_lib.build_module(chunks)
      bundle = %Bundle{modules: %{mod => %{binary: evil, md5: "", hash: ""}}}

      {shadows, grown} = peak_memory(fn -> Hotcode.Shadow.load(bundle, [mod]) end)
      assert shadows == %{}
      assert grown < 40 * 1_048_576

      # a normal beam still gets its shadow
      ok = %Bundle{modules: %{mod => %{binary: bin, md5: "", hash: ""}}}
      shadows = Hotcode.Shadow.load(ok, [mod])
      assert Map.has_key?(shadows, mod)
      Hotcode.Shadow.unload(shadows)
    end
  end
end
