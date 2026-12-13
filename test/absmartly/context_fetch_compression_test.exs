defmodule ABSmartly.ContextFetchCompressionTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias ABSmartly.{Context, SDK}
  alias ABSmartly.HTTP.{Client, ContentDecoding}

  defp context_body(name) do
    Jason.encode!(%{
      "experiments" => [
        %{
          "id" => 1,
          "name" => name,
          "iteration" => 1,
          "unitType" => "session_id",
          "seedHi" => 0,
          "seedLo" => 0,
          "split" => [0.5, 0.5],
          "trafficSeedHi" => 0,
          "trafficSeedLo" => 0,
          "trafficSplit" => [0.0, 1.0],
          "fullOnVariant" => 0,
          "applications" => [%{"name" => "website"}],
          "variants" => [%{"name" => "A", "config" => nil}, %{"name" => "B", "config" => nil}],
          "audience" => nil
        }
      ]
    })
  end

  defp encode(body, nil), do: body
  defp encode(body, "gzip"), do: :zlib.gzip(body)
  defp encode(body, "x-gzip"), do: :zlib.gzip(body)

  defp encode(body, "br") do
    {:ok, compressed} = :brotli.encode(body)
    IO.iodata_to_binary(compressed)
  end

  defp encode(body, "br, gzip"), do: body |> encode("br") |> encode("gzip")

  # Only tests that take `server` start the loopback server.
  setup context do
    if context[:server] != false do
      {:ok, server} = start_server()
      on_exit(fn -> :gen_tcp.close(server.listen) end)
      {:ok, server: server}
    else
      :ok
    end
  end

  defp sdk(server, retries \\ 0) do
    {:ok, sdk} =
      SDK.new(
        endpoint: "http://127.0.0.1:#{server.port}",
        api_key: "test-api-key",
        application: "website",
        environment: "test",
        retries: retries
      )

    sdk
  end

  defp serve(server, name, coding, body \\ nil) do
    Agent.update(server.response, fn _ -> {coding, body || encode(context_body(name), coding)} end)
  end

  defp experiments(ctx), do: Context.experiments(ctx)

  defp accept_encoding(request), do: header(request, "accept-encoding")

  defp without_brotli(_context) do
    Application.put_env(:absmartly, :brotli_nif, :absmartly_test_no_brotli_nif)
    on_exit(fn -> Application.delete_env(:absmartly, :brotli_nif) end)
  end

  describe "without the brotli dependency" do
    setup :without_brotli

    test "the context GET requests gzip only, and a gzip body is decoded", %{server: server} do
      serve(server, "exp_gzip_only", "gzip")
      {:ok, ctx} = SDK.create_context(sdk(server), %{"session_id" => "u1"})
      assert experiments(ctx) == ["exp_gzip_only"]
      assert [request] = collect_requests(1)
      assert accept_encoding(request) == "gzip"
      GenServer.stop(ctx)
    end

    test "plain JSON labelled br loads as in 1.1.0", %{server: server} do
      serve(server, "exp_br_label", "br", context_body("exp_br_label"))
      {:ok, ctx} = SDK.create_context(sdk(server), %{"session_id" => "u1"})
      assert experiments(ctx) == ["exp_br_label"]
      GenServer.stop(ctx)
    end
  end

  test "the publish PUT is unchanged: it asks for no encoding", %{server: server} do
    assert :ok =
             Client.publish_events(
               "http://127.0.0.1:#{server.port}",
               "test-api-key",
               "website",
               "test",
               %{"units" => []},
               0
             )

    assert [%{method: "PUT"} = request] = collect_requests(1)
    refute List.keymember?(request.headers, "accept-encoding", 0)
  end

  test "a gzip body is decoded after a retried server error", %{server: server} do
    serve(server, "exp_retried", "gzip")
    Agent.update(server.failures, fn _ -> 1 end)
    {:ok, ctx} = SDK.create_context(sdk(server, 1), %{"session_id" => "u1"})
    assert experiments(ctx) == ["exp_retried"]
    assert length(collect_requests(2)) == 2
    GenServer.stop(ctx)
  end

  for coding <- [nil, "gzip", "x-gzip", "br", "br, gzip"] do
    @coding coding
    test "a #{coding || "plain"} context body is decoded on creation and on refresh",
         %{server: server} do
      serve(server, "exp_created", @coding)
      {:ok, ctx} = SDK.create_context(sdk(server), %{"session_id" => "u1"})
      assert experiments(ctx) == ["exp_created"]

      serve(server, "exp_refreshed", @coding)
      assert Context.refresh(ctx) == :ok
      assert experiments(ctx) == ["exp_refreshed"]

      for request <- collect_requests(2) do
        assert request.method == "GET"
        assert accept_encoding(request) == "br, gzip"
      end

      GenServer.stop(ctx)
    end
  end

  for header <- ["content-encoding", "CONTENT-ENCODING"] do
    @header header
    test "the #{header} header and its value are matched case-insensitively",
         %{server: server} do
      serve(server, nil, nil, :zlib.gzip(context_body("exp_case")))
      Agent.update(server.response, fn {_, body} -> {{@header, "GZIP"}, body} end)
      {:ok, ctx} = SDK.create_context(sdk(server), %{"session_id" => "u1"})
      assert experiments(ctx) == ["exp_case"]
      GenServer.stop(ctx)
    end
  end

  test "a coding the SDK does not decode leaves the body as in 1.1.0", %{server: server} do
    serve(server, "exp_unknown", "utf-8", context_body("exp_unknown"))
    {:ok, ctx} = SDK.create_context(sdk(server), %{"session_id" => "u1"})
    assert experiments(ctx) == ["exp_unknown"]
    GenServer.stop(ctx)
  end

  test "identity is not a coding to undo", %{server: server} do
    serve(server, "exp_identity", "identity", context_body("exp_identity"))
    {:ok, ctx} = SDK.create_context(sdk(server), %{"session_id" => "u1"})
    assert experiments(ctx) == ["exp_identity"]
    GenServer.stop(ctx)
  end

  test "plain JSON labelled gzip fails the context fetch", %{server: server} do
    serve(server, nil, "gzip", context_body("exp_plain_labelled_gzip"))

    assert SDK.create_context(sdk(server), %{"session_id" => "u1"}) ==
             {:error, "Invalid JSON response"}
  end

  for {label, coding, body} <- [
        {"a corrupt gzip body", "gzip", "not gzip"},
        {"a truncated gzip body", "gzip",
         binary_part(:zlib.gzip(String.duplicate("x", 4096)), 0, 20)},
        {"a gzip body without its trailer", "gzip",
         binary_part(:zlib.gzip("{}"), 0, byte_size(:zlib.gzip("{}")) - 8)},
        {"a gzip body with trailing bytes", "gzip", :zlib.gzip("{}") <> "junk"},
        {"a corrupt br body", "br", "not brotli"}
      ] do
    @coding coding
    @body body
    test "#{label} is rejected by the decoder and fails the context fetch",
         %{server: server} do
      response = %HTTPoison.Response{headers: [{"Content-Encoding", @coding}], body: @body}
      assert ContentDecoding.decode(response) == {:error, "Invalid JSON response"}

      serve(server, nil, @coding, @body)

      assert SDK.create_context(sdk(server), %{"session_id" => "u1"}) ==
               {:error, "Invalid JSON response"}
    end
  end

  @tag server: false
  test "the decoded-size limit is 512 MiB by default" do
    assert ContentDecoding.max_decoded_size() == 512 * 1024 * 1024
  end

  # With no override, a 16 MiB body (well above any smaller default a decoder
  # might use) decodes in full. The br fixture is from the reference encoder:
  # erl-brotli's encoder drops data on long repetitive input.
  for coding <- ["gzip", "x-gzip", "br"] do
    @coding coding
    @tag server: false
    test "a #{coding} context body above 16 MiB decodes under the default limit" do
      refute Application.get_env(:absmartly, :max_decoded_size)
      body = :binary.copy("{}", 8 * 1024 * 1024 + 1)

      encoded =
        if @coding == "br",
          do: File.read!(Path.expand("../fixtures/br_16mib.br", __DIR__)),
          else: :zlib.gzip(body)

      response = %HTTPoison.Response{headers: [{"Content-Encoding", @coding}], body: encoded}
      assert ContentDecoding.decode(response) == {:ok, body}
    end
  end

  for coding <- ["gzip", "br"] do
    @coding coding
    @tag server: false
    test "a #{coding} context body is decoded up to the configured limit" do
      Application.put_env(:absmartly, :max_decoded_size, 100_000)
      on_exit(fn -> Application.delete_env(:absmartly, :max_decoded_size) end)

      for {size, expected} <- [{100_000, :ok}, {100_001, :error}] do
        body = String.duplicate("x", size)

        response = %HTTPoison.Response{
          headers: [{"Content-Encoding", @coding}],
          body: encode(body, @coding)
        }

        assert elem(ContentDecoding.decode(response), 0) == expected, "#{size} bytes"
      end
    end
  end

  @tag server: false
  test "every member of a multi-member gzip body is decoded" do
    body = :zlib.gzip(~s({"experiments":)) <> :zlib.gzip("[]}")
    response = %HTTPoison.Response{headers: [{"Content-Encoding", "gzip"}], body: body}
    assert ContentDecoding.decode(response) == {:ok, ~s({"experiments":[]})}
  end

  # Below 0.3.4 the bundled decoder has an out-of-bounds write
  # (EEF-CVE-2026-111497); 0.3.2 also decodes a body over 4 MiB short.
  @tag server: false
  test "the optional brotli requirement starts at 0.3.4" do
    {_, requirement, opts} = List.keyfind(Mix.Project.config()[:deps], :brotli, 0)
    assert opts[:optional]
    refute Version.match?("0.3.2", requirement)
    refute Version.match?("0.3.3", requirement)
    assert Version.match?("0.3.4", requirement)
    assert Version.match?(to_string(Application.spec(:brotli, :vsn)), requirement)
  end

  @tag server: false
  test "a br body whose output spans several decoder buffers is decoded" do
    body = :crypto.strong_rand_bytes(6_000_000) |> Base.encode64()
    compressed = encode(body, "br")
    max = ContentDecoding.max_decoded_size()
    assert ContentDecoding.unbrotli(compressed, max) == {:ok, body}

    assert ContentDecoding.unbrotli(binary_part(compressed, 0, byte_size(compressed) - 10), max) ==
             :error
  end

  for {label, tail} <- [{"trailing bytes", "junk"}, {"a second stream", :second}] do
    @tail tail
    test "a br body with #{label} after a complete stream fails, and refresh keeps the context",
         %{server: server} do
      serve(server, "exp_old", "br")
      {:ok, ctx} = SDK.create_context(sdk(server), %{"session_id" => "u1"})

      stream = encode(context_body("exp_new"), "br")
      tail = if @tail == :second, do: stream, else: @tail
      serve(server, nil, "br", stream <> tail)

      assert {:error, _} = Context.refresh(ctx)
      assert experiments(ctx) == ["exp_old"]
      GenServer.stop(ctx)
    end
  end

  # The bombs expand to 2 GiB (br, encoded by the reference brotli library)
  # and 64 MiB (gzip). OTP checks the heap cap (binaries included, ~16 MiB)
  # at each garbage collection and kills the process past it, so a decoder
  # that expands in full before checking the bound fails.
  @tag server: false
  test "a br or gzip bomb stops at the bound without expanding in memory" do
    bomb = File.read!(Path.expand("../fixtures/br_bomb_2gib.br", __DIR__))
    gzip_bomb = :zlib.gzip(:binary.copy(<<0>>, 64 * 1024 * 1024))

    for {decode, body} <- [
          {&ContentDecoding.unbrotli/2, bomb},
          {&ContentDecoding.gunzip/2, gzip_bomb}
        ] do
      {_pid, ref} =
        spawn_monitor(fn ->
          Process.flag(:max_heap_size, %{
            size: 2_000_000,
            kill: true,
            error_logger: false,
            include_shared_binaries: true
          })

          exit({:decoded, decode.(body, 1_000_000)})
        end)

      assert_receive {:DOWN, ^ref, :process, _, {:decoded, :error}}, 10_000
    end
  end

  # A brotli NIF that cannot load logs a warning on every load attempt, so the
  # SDK tries it once, even when the first fetches run concurrently.
  @tag server: false
  test "a brotli NIF that fails to load is tried once" do
    dir =
      Path.join(System.tmp_dir!(), "absmartly_failing_nif_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    attempts = :counters.new(1, [])
    :persistent_term.put(:absmartly_test_load_attempts, attempts)

    file = Path.join(dir, "absmartly_test_failing_nif.erl")

    File.write!(file, """
    -module(absmartly_test_failing_nif).
    -on_load(init/0).
    init() -> counters:add(persistent_term:get(absmartly_test_load_attempts), 1, 1), error.
    """)

    {:ok, module} = :compile.file(String.to_charlist(file), outdir: String.to_charlist(dir))
    :code.add_patha(String.to_charlist(dir))
    Application.put_env(:absmartly, :brotli_nif, module)

    on_exit(fn ->
      Application.delete_env(:absmartly, :brotli_nif)
      :persistent_term.erase({ContentDecoding, module})
      :persistent_term.erase(:absmartly_test_load_attempts)
      :code.del_path(String.to_charlist(dir))
      File.rm_rf!(dir)
    end)

    ExUnit.CaptureLog.capture_log(fn ->
      results =
        1..16
        |> Enum.map(fn _ -> Task.async(fn -> ContentDecoding.accept_encoding() end) end)
        |> Task.await_many()

      assert Enum.uniq(results) == ["gzip"]
      assert ContentDecoding.accept_encoding() == "gzip"
    end)

    assert :counters.get(attempts, 1) == 1

    :global.set_lock({{ContentDecoding, module}, self()}, [node()])

    try do
      assert Task.await(Task.async(&ContentDecoding.accept_encoding/0), 1_000) == "gzip"
    after
      :global.del_lock({{ContentDecoding, module}, self()}, [node()])
    end
  end

  defp start_server do
    test_pid = self()
    {:ok, response} = Agent.start_link(fn -> {nil, "{}"} end)
    {:ok, failures} = Agent.start_link(fn -> 0 end)

    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listen)
    server = %{listen: listen, port: port, response: response, failures: failures}
    spawn_link(fn -> accept_loop(listen, test_pid, server) end)
    {:ok, server}
  end

  defp accept_loop(listen, test_pid, server) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        handle_connection(socket, test_pid, server)
        accept_loop(listen, test_pid, server)

      {:error, _} ->
        :ok
    end
  end

  defp handle_connection(socket, test_pid, server) do
    request = read_request(socket, "")
    send(test_pid, {:request, request})
    fail? = Agent.get_and_update(server.failures, &{&1 > 0, max(&1 - 1, 0)})

    {status, coding, body} =
      cond do
        fail? -> {"503 Service Unavailable", nil, "unavailable"}
        request.method == "GET" -> Tuple.insert_at(Agent.get(server.response, & &1), 0, "200 OK")
        true -> {"200 OK", nil, "{}"}
      end

    encoding_header =
      case coding do
        nil -> ""
        {name, value} -> "#{name}: #{value}\r\n"
        value -> "Content-Encoding: #{value}\r\n"
      end

    :gen_tcp.send(
      socket,
      "HTTP/1.1 #{status}\r\nContent-Type: application/json\r\n" <>
        encoding_header <>
        "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
    )

    :gen_tcp.close(socket)
  end

  defp read_request(socket, acc) do
    case String.split(acc, "\r\n\r\n", parts: 2) do
      [head, rest] ->
        [request_line | header_lines] = String.split(head, "\r\n")
        [method | _] = String.split(request_line, " ")

        headers =
          for line <- header_lines, [k, v] = String.split(line, ":", parts: 2) do
            {String.downcase(k), String.trim(v)}
          end

        {_, length} = List.keyfind(headers, "content-length", 0, {nil, "0"})
        read_body(socket, rest, String.to_integer(length))
        %{method: method, headers: headers}

      [_partial] ->
        {:ok, chunk} = :gen_tcp.recv(socket, 0, 5000)
        read_request(socket, acc <> chunk)
    end
  end

  defp read_body(_socket, body, length) when byte_size(body) >= length, do: body

  defp read_body(socket, body, length) do
    {:ok, chunk} = :gen_tcp.recv(socket, 0, 5000)
    read_body(socket, body <> chunk, length)
  end

  defp header(request, name) do
    for({^name, v} <- request.headers, do: v) |> Enum.join(", ")
  end

  defp collect_requests(n) do
    for _ <- 1..n do
      receive do
        {:request, request} -> request
      after
        5000 -> flunk("expected #{n} requests")
      end
    end
  end
end
