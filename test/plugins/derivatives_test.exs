defmodule EmAttachments.Plugins.DerivativesTest do
  use ExUnit.Case, async: true

  alias EmAttachments.{Plugins.Derivatives, SourceFile, TempFile, MemoryFile, Backends.Local}
  alias EmAttachments.Test.Fixtures

  # ---------------------------------------------------------------------------
  # Spy backends — records finalize/2 calls as messages to the calling process.
  # self() inside finalize/2 is the process that called after_confirm/2, which is
  # the test process when tests invoke Derivatives.after_confirm/2 synchronously.
  # ---------------------------------------------------------------------------

  defmodule SpyBackend do
    def finalize(id, opts) do
      send(self(), {:finalize, id, opts})
      :ok
    end
  end

  defmodule SpyBackendNotFound do
    def finalize(id, _opts) do
      send(self(), {:finalize, id})
      {:error, :not_found}
    end
  end

  # ---------------------------------------------------------------------------
  # Test uploaders / fixture helpers
  # ---------------------------------------------------------------------------

  defmodule UploaderWithDerivatives do
    def handle(:derivatives, %{file: file}) do
      content = File.read!(SourceFile.local_path!(file))
      %{copy: content}
    end

    def handle(_, _), do: :skip
  end

  defmodule UploaderWithTempFileDerivative do
    def handle(:derivatives, %{file: file}) do
      input = SourceFile.local_path!(file)
      output = Path.join(System.tmp_dir!(), "deriv_tf_#{rand_id()}.copy")
      File.cp!(input, output)
      %{processed: TempFile.new(output, "processed")}
    end

    def handle(_, _), do: :skip
    defp rand_id, do: :crypto.strong_rand_bytes(4) |> Base.url_encode64(padding: false)
  end

  defmodule UploaderWithMemoryFileDerivative do
    def handle(:derivatives, %{file: file}) do
      data = File.read!(SourceFile.local_path!(file))
      source = MemoryFile.new(data, "processed")
      send(self(), {:memory_derivative, source})
      %{processed: source}
    end

    def handle(_, _), do: :skip
  end

  defmodule ErrorBackend do
    def put(_id, source, opts) do
      path = SourceFile.local_path!(source)
      send(opts[:test_pid], {:failed_derivative, source, path})
      {:error, :store_failed}
    end
  end

  defmodule RaisingBackend do
    def put(_id, source, opts) do
      path = SourceFile.local_path!(source)
      send(opts[:test_pid], {:raised_derivative, source, path})
      raise "store crashed"
    end
  end

  defmodule PartialFailureBackend do
    def put(id, source, opts) do
      _ = SourceFile.local_path!(source)
      send(opts[:test_pid], {:attempted, id})

      Agent.get_and_update(opts[:counter], fn
        0 -> {:ok, 1}
        count -> {{:error, :store_failed}, count + 1}
      end)
    end

    def delete(id, opts) do
      send(opts[:test_pid], {:rolled_back, id})
      :ok
    end
  end

  defmodule TwoMemoryDerivatives do
    def handle(:derivatives, %{file: file}) do
      data = File.read!(SourceFile.local_path!(file))
      %{first: MemoryFile.new(data, "first"), second: MemoryFile.new(data, "second")}
    end

    def handle(_, _), do: :skip
  end

  defmodule ConcurrencyBackend do
    def put(_id, source, opts) do
      _ = SourceFile.local_path!(source)

      Agent.update(opts[:tracker], fn state ->
        active = state.active + 1
        %{state | active: active, max: max(state.max, active)}
      end)

      Process.sleep(20)
      Agent.update(opts[:tracker], &%{&1 | active: &1.active - 1})
      :ok
    end
  end

  defmodule FourMemoryDerivatives do
    def handle(:derivatives, %{file: file}) do
      data = File.read!(SourceFile.local_path!(file))

      Map.new(1..4, fn index ->
        {index, MemoryFile.new(data, "variant-#{index}")}
      end)
    end

    def handle(_, _), do: :skip
  end

  defmodule UploaderWithCmdDerivative do
    def handle(:derivatives, _) do
      %{copy: {:cmd, "cp", [:input, :output]}}
    end

    def handle(_, _), do: :skip
  end

  defmodule UploaderWithCmdStdoutDerivative do
    def handle(:derivatives, _) do
      %{content: {:cmd_stdout, "cat", [:input]}}
    end

    def handle(_, _), do: :skip
  end

  defmodule UploaderWithImageResize do
    def handle(:derivatives, _) do
      %{thumb: {:cmd_stdout, "magick", [:input, "-resize", "5x5!", "png:-"]}}
    end

    def handle(_, _), do: :skip
  end

  # Reads the :mime plugin's data via EmAttachments.plugin_data/2 and only
  # generates a derivative for images.
  defmodule UploaderUsingPluginData do
    def handle(:derivatives, %{file: file} = ctx) do
      case EmAttachments.plugin_data(ctx, :mime) do
        %{type: "image/" <> _} ->
          %{copy: File.read!(SourceFile.local_path!(file))}

        _ ->
          :skip
      end
    end

    def handle(_, _), do: :skip
  end

  # ---------------------------------------------------------------------------
  # Setup
  # ---------------------------------------------------------------------------

  setup do
    dir = Path.join(System.tmp_dir!(), "deriv_test_#{unique()}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    backend = {Local, [fs_path: dir, render_path: "/files"]}
    {:ok, backend: backend}
  end

  defp upload_ctx(uploader, plugins \\ %{}),
    do: %{
      plugin_key: :derivatives,
      uploader: uploader,
      deps: %{},
      plugins: plugins,
      plugin_opts: []
    }

  defp file_with_variants(variants) do
    %{
      id: "main",
      storage: :store,
      metadata: %{
        size: 0,
        filename: "img.png",
        plugins: %{derivatives: %{variants: variants}}
      },
      uploader: "T"
    }
  end

  # ---------------------------------------------------------------------------
  # upload/3
  # ---------------------------------------------------------------------------

  describe "upload/3" do
    test "generates and uploads variants to store backend", %{backend: {mod, opts}} do
      tf = TempFile.new(Fixtures.png_path(), "img.png")

      assert {:ok, %{variants: %{copy: %{id: _, storage: :store}}}} =
               Derivatives.upload(tf, {mod, opts}, upload_ctx(UploaderWithDerivatives))
    end

    test "returns :skip when uploader has no handle/2", %{backend: {mod, opts}} do
      tf = TempFile.new(Fixtures.png_path(), "img.png")
      assert :skip = Derivatives.upload(tf, {mod, opts}, upload_ctx(__MODULE__))
    end

    test "returns :skip when handle/2 returns :skip", %{backend: {mod, opts}} do
      defmodule SkipUploader do
        def handle(_, _), do: :skip
      end

      tf = TempFile.new(Fixtures.png_path(), "img.png")
      assert :skip = Derivatives.upload(tf, {mod, opts}, upload_ctx(SkipUploader))
    end

    test "handle/2 receives prior plugin data via ctx.plugins", %{backend: {mod, opts}} do
      tf = TempFile.new(Fixtures.png_path(), "img.png")
      plugins = %{mime: %{type: "image/png", extension: "png"}}

      assert {:ok, %{variants: %{copy: %{id: _, storage: :store}}}} =
               Derivatives.upload(tf, {mod, opts}, upload_ctx(UploaderUsingPluginData, plugins))
    end

    test "handle/2 can skip based on prior plugin data", %{backend: {mod, opts}} do
      tf = TempFile.new(Fixtures.png_path(), "img.png")
      plugins = %{mime: %{type: "application/pdf", extension: "pdf"}}

      assert :skip =
               Derivatives.upload(tf, {mod, opts}, upload_ctx(UploaderUsingPluginData, plugins))
    end
  end

  # ---------------------------------------------------------------------------
  # destroy/2
  # ---------------------------------------------------------------------------

  describe "destroy/2" do
    test "deletes all derivative assets from the backend", %{backend: {mod, opts} = backend} do
      tf = TempFile.new(Fixtures.png_path(), "img.png")

      {:ok, data} =
        Derivatives.upload(tf, {mod, opts}, upload_ctx(UploaderWithDerivatives))

      file = %{
        id: "main",
        storage: :store,
        metadata: %{filename: "img.png", size: tf.size, plugins: %{derivatives: data}},
        uploader: "T"
      }

      assert :ok =
               Derivatives.destroy(file, %{
                 plugin_key: :derivatives,
                 plugin_opts: [],
                 backend: backend
               })

      for {_key, %{id: id}} <- data.variants do
        refute File.exists?(Path.join(opts[:fs_path], id))
      end
    end
  end

  # ---------------------------------------------------------------------------
  # after_confirm/2
  # ---------------------------------------------------------------------------

  describe "after_confirm/2" do
    test "calls finalize on each derivative with merged opts when backend exports finalize/2" do
      file =
        file_with_variants(%{
          thumb: %{id: "deriv-thumb", storage: :store},
          small: %{id: "deriv-small", storage: :store}
        })

      ctx = %{
        plugin_key: :derivatives,
        plugin_opts: [],
        backend: {SpyBackend, [bucket: "mybucket", acl: :private]},
        finalize_opts: [acl: :public_read]
      }

      assert :ok = Derivatives.after_confirm(file, ctx)

      # Both variants must be finalized with merged opts (finalize_opts overrides backend_opts)
      ids_finalized =
        for _ <- 1..2 do
          assert_receive {:finalize, id, opts}
          assert opts[:acl] == :public_read
          assert opts[:bucket] == "mybucket"
          id
        end

      assert Enum.sort(ids_finalized) == ["deriv-small", "deriv-thumb"]
      refute_received {:finalize, _, _}
    end

    test "handles nested derivative trees" do
      file =
        file_with_variants(%{
          group: %{
            large: %{id: "nested-large", storage: :store},
            small: %{id: "nested-small", storage: :store}
          }
        })

      ctx = %{
        plugin_key: :derivatives,
        plugin_opts: [],
        backend: {SpyBackend, []},
        finalize_opts: [acl: :public_read]
      }

      assert :ok = Derivatives.after_confirm(file, ctx)

      ids =
        for _ <- 1..2,
            do:
              (
                assert_receive({:finalize, id, _})
                id
              )

      assert Enum.sort(ids) == ["nested-large", "nested-small"]
    end

    test "skips finalize when backend does not export finalize/2" do
      file = file_with_variants(%{thumb: %{id: "deriv-1", storage: :store}})

      ctx = %{
        plugin_key: :derivatives,
        plugin_opts: [],
        backend: {Local, [fs_path: "/tmp", render_path: "/f"]},
        finalize_opts: [acl: :public_read]
      }

      assert :ok = Derivatives.after_confirm(file, ctx)
      refute_received {:finalize, _, _}
    end

    test "returns :ok and logs warning when backend returns {:error, :not_found}" do
      file = file_with_variants(%{thumb: %{id: "gone", storage: :store}})

      ctx = %{
        plugin_key: :derivatives,
        plugin_opts: [],
        backend: {SpyBackendNotFound, []},
        finalize_opts: []
      }

      assert :ok = Derivatives.after_confirm(file, ctx)
      assert_received {:finalize, "gone"}
    end

    test "returns :ok when file has no derivatives" do
      file = file_with_variants(%{})

      ctx = %{
        plugin_key: :derivatives,
        plugin_opts: [],
        backend: {SpyBackend, []},
        finalize_opts: []
      }

      assert :ok = Derivatives.after_confirm(file, ctx)
      refute_received {:finalize, _, _}
    end

    test "defaults finalize_opts to [] when key is absent from ctx" do
      file = file_with_variants(%{thumb: %{id: "d1", storage: :store}})

      # ctx without :finalize_opts — should not crash; ACL stays as the backend default
      ctx = %{
        plugin_key: :derivatives,
        plugin_opts: [],
        backend: {SpyBackend, [acl: :private]}
      }

      assert :ok = Derivatives.after_confirm(file, ctx)
      assert_receive {:finalize, "d1", opts}
      assert opts[:acl] == :private
    end
  end

  # ---------------------------------------------------------------------------
  # url/3
  # ---------------------------------------------------------------------------

  describe "url/3" do
    test "returns derivative URL when path navigates to a stored file", %{backend: backend} do
      file = %{
        id: "main",
        storage: :store,
        metadata: %{
          size: 0,
          filename: "f",
          plugins: %{derivatives: %{variants: %{copy: %{id: "deriv-id", storage: :store}}}}
        },
        uploader: "T"
      }

      ctx = %{plugin_key: :derivatives, plugin_opts: [], backend: backend}
      assert {:ok, url} = Derivatives.url(file, [:copy], ctx)
      assert url =~ "deriv-id"
    end

    test "returns :skip when plugin_call_opts is nil" do
      ctx = %{plugin_key: :derivatives, plugin_opts: [], backend: {Local, []}}
      assert :skip = Derivatives.url(%{}, nil, ctx)
    end

    test "returns :skip when derivative not found" do
      file = %{
        id: "main",
        storage: :store,
        metadata: %{size: 0, filename: "f", plugins: %{derivatives: %{}}},
        uploader: "T"
      }

      ctx = %{
        plugin_key: :derivatives,
        plugin_opts: [],
        backend: {Local, [fs_path: "/tmp", render_path: "/f"]}
      }

      assert :skip = Derivatives.url(file, [:missing], ctx)
    end
  end

  # ---------------------------------------------------------------------------
  # Source passthrough types
  # ---------------------------------------------------------------------------

  describe "upload/3 — source passthrough types" do
    test "accepts TempFile returned directly from handle/2", %{backend: {mod, opts}} do
      tf = TempFile.new(Fixtures.png_path(), "img.png")

      assert {:ok, %{variants: %{processed: %{id: _, storage: :store}}}} =
               Derivatives.upload(tf, {mod, opts}, upload_ctx(UploaderWithTempFileDerivative))
    end

    test "accepts MemoryFile returned directly from handle/2", %{backend: {mod, opts}} do
      tf = TempFile.new(Fixtures.png_path(), "img.png")

      assert {:ok, %{variants: %{processed: %{id: _, storage: :store}}}} =
               Derivatives.upload(tf, {mod, opts}, upload_ctx(UploaderWithMemoryFileDerivative))

      assert_receive {:memory_derivative, source}
      refute Process.alive?(source.pid)
    end

    test "cleans derivative sources when the backend returns an error" do
      tf = TempFile.new(Fixtures.png_path(), "img.png")

      assert {:error, :store_failed} =
               Derivatives.upload(
                 tf,
                 {ErrorBackend, [test_pid: self()]},
                 upload_ctx(UploaderWithMemoryFileDerivative)
               )

      assert_receive {:failed_derivative, source, path}
      refute Process.alive?(source.pid)
      refute File.exists?(path)
    end

    test "rolls back variants that succeeded when another variant fails" do
      {:ok, counter} = Agent.start_link(fn -> 0 end)
      tf = TempFile.new(Fixtures.png_path(), "img.png")

      assert {:error, :store_failed} =
               Derivatives.upload(
                 tf,
                 {PartialFailureBackend, [counter: counter, test_pid: self()]},
                 upload_ctx(TwoMemoryDerivatives)
               )

      attempted =
        for _ <- 1..2,
            do:
              (
                assert_receive({:attempted, id})
                id
              )

      rolled_back =
        for _ <- 1..2,
            do:
              (
                assert_receive({:rolled_back, id})
                id
              )

      assert Enum.sort(rolled_back) == Enum.sort(attempted)
      Agent.stop(counter)
    end

    test "bounds concurrent derivative uploads to the configured limit" do
      {:ok, tracker} = Agent.start_link(fn -> %{active: 0, max: 0} end)
      tf = TempFile.new(Fixtures.png_path(), "img.png")
      ctx = %{upload_ctx(FourMemoryDerivatives) | plugin_opts: [max_concurrency: 2]}

      assert {:ok, %{variants: variants}} =
               Derivatives.upload(tf, {ConcurrencyBackend, [tracker: tracker]}, ctx)

      assert map_size(variants) == 4
      assert Agent.get(tracker, & &1.max) == 2
      Agent.stop(tracker)
    end

    test "cleans derivative sources when an upload task exits" do
      tf = TempFile.new(Fixtures.png_path(), "img.png")
      previous_flag = Process.flag(:trap_exit, true)

      try do
        assert {:error, {:task_exit, {%RuntimeError{message: "store crashed"}, _stack}}} =
                 Derivatives.upload(
                   tf,
                   {RaisingBackend, [test_pid: self()]},
                   upload_ctx(UploaderWithMemoryFileDerivative)
                 )

        assert_receive {:raised_derivative, source, path}
        refute Process.alive?(source.pid)
        refute File.exists?(path)
      after
        Process.flag(:trap_exit, previous_flag)
      end
    end

    test "{:cmd, ...} tuple auto-executes with input path supplied", %{backend: {mod, opts}} do
      tf = TempFile.new(Fixtures.png_path(), "img.png")

      assert {:ok, %{variants: %{copy: %{id: _, storage: :store}}}} =
               Derivatives.upload(tf, {mod, opts}, upload_ctx(UploaderWithCmdDerivative))
    end

    test "{:cmd_stdout, ...} tuple captures stdout as uploaded derivative", %{
      backend: {mod, opts}
    } do
      tf = TempFile.new(Fixtures.png_path(), "img.png")

      assert {:ok, %{variants: %{content: %{id: id, storage: :store}}}} =
               Derivatives.upload(tf, {mod, opts}, upload_ctx(UploaderWithCmdStdoutDerivative))

      assert {:ok, stored_content} = Local.get(id, opts)
      assert byte_size(stored_content) > 0
    end

    test "{:cmd_stdout, magick resize} generates PNG thumbnail from binary MemoryFile input",
         %{backend: {mod, opts}} do
      mf = MemoryFile.new(Fixtures.proper_png(), "photo.png")

      assert {:ok, %{variants: %{thumb: %{id: id, storage: :store}}}} =
               Derivatives.upload(mf, {mod, opts}, upload_ctx(UploaderWithImageResize))

      assert {:ok, stored} = Local.get(id, opts)
      assert <<0x89, ?P, ?N, ?G, _::binary>> = stored

      MemoryFile.cleanup(mf)
    end
  end

  defp unique, do: :crypto.strong_rand_bytes(4) |> Base.url_encode64(padding: false)

  describe "asset/3" do
    test "the stored derivative at a path, nil when the file has none there" do
      file = %{
        metadata: %{
          plugins: %{
            derivatives: %{variants: %{thumb: %{id: "t.jpg"}, sizes: %{small: %{id: "s.jpg"}}}}
          }
        }
      }

      assert Derivatives.asset(file, :derivatives, [:thumb]) == %{id: "t.jpg"}
      assert Derivatives.asset(file, :derivatives, [:sizes, :small]) == %{id: "s.jpg"}
      assert Derivatives.asset(file, :derivatives, [:sizes]) == nil
      assert Derivatives.asset(file, :derivatives, [:thumb, :more]) == nil
      assert Derivatives.asset(file, :derivatives, [:missing]) == nil
      assert Derivatives.asset(file, :other, [:thumb]) == nil
      assert Derivatives.asset(%{metadata: %{}}, :derivatives, [:thumb]) == nil
    end
  end
end
