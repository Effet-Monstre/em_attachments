defmodule EmAttachments.Backends.S3 do
  @moduledoc """
  S3 backend using AWS Signature v4. No ExAws dependency.

  Options:
    - `:bucket` (required) — S3 bucket name
    - `:prefix` — key prefix, defaults to `"uploads"`
    - `:region` — AWS region, defaults to `"us-east-1"` or `AWS_REGION` env var
    - `:access_key_id` — defaults to `AWS_ACCESS_KEY_ID` env var
    - `:secret_access_key` — defaults to `AWS_SECRET_ACCESS_KEY` env var
    - `:acl` — `:private` (default) | `:public_read` | `:authenticated_read`
    - `:url_expires_in` — presigned URL TTL in seconds, defaults to 3600
    - `:req_options` — options merged into each Req call

  ## Finalization / ACL promotion

  When the Sweeper confirms a permanent upload it calls `finalize/2` with opts merged
  from the backend config and `Config.finalize_opts/0`. Use `finalize_opts` to supply
  the desired target ACL:

      config :em_attachments, :config,
        finalize_opts: [acl: :public_read]

  When an `:acl` is configured, `finalize/2` issues a `PutObjectAcl` request (`PUT ?acl=`)
  for the object and returns `:ok` on success, `{:error, :not_found}` if the object is
  gone, or `{:error, reason}` for other errors. The Derivatives plugin's `after_confirm/2`
  callback propagates this call to every derivative variant automatically.

  When no `:acl` is configured, `finalize/2` is a no-op (`:ok`): the object already has the
  bucket default after upload, and buckets with Object Ownership "bucket owner enforced"
  reject ACL requests with `AccessControlListNotSupported`.
  """

  @behaviour EmAttachments.Backend

  alias EmAttachments.{BackendFile, SourceFile}
  alias EmAttachments.Backends.S3.Signer

  @response_keys ~w(content_type content_disposition cache_control content_language content_encoding expires)a

  @impl true
  def put(id, %BackendFile{} = source, opts) do
    state = BackendFile.state(source)

    if state.backend_mod == __MODULE__ and same_bucket?(state.backend_opts, opts) do
      copy_object(state.id, state.backend_opts, id, opts)
    else
      do_put(id, source, opts)
    end
  end

  def put(id, source, opts) do
    do_put(id, source, opts)
  end

  @impl true
  def get(id, opts) do
    url = object_url(id, opts)
    headers = Signer.sign_request(:get, url, %{}, :unsigned, opts)

    case Req.get(url, request_options(opts, headers: headers)) do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: s, body: b}} -> {:error, {s, b}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def head(id, opts) do
    url = object_url(id, opts)
    headers = Signer.sign_request(:head, url, %{}, :unsigned, opts)

    case Req.head(url, request_options(opts, headers: headers)) do
      {:ok, %{status: 200} = response} ->
        case Req.Response.get_header(response, "content-length") do
          [length | _] -> {:ok, %{size: String.to_integer(length)}}
          [] -> {:error, :no_content_length}
        end

      {:ok, %{status: 404}} ->
        {:error, :not_found}

      {:ok, %{status: s, body: b}} ->
        {:error, {s, b}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def get_range(id, first, last, opts) do
    url = object_url(id, opts)
    range = %{"range" => "bytes=#{first}-#{last}"}
    headers = Signer.sign_request(:get, url, range, :unsigned, opts)

    case Req.get(url, request_options(opts, headers: headers, decode_body: false)) do
      {:ok, %{status: 206, body: body}} ->
        {:ok, body}

      {:ok, %{status: 200, body: body}} ->
        {:ok, binary_part(body, 0, min(byte_size(body), last - first + 1))}

      # An empty object has no byte to give.
      {:ok, %{status: 416}} ->
        {:ok, ""}

      {:ok, %{status: 404}} ->
        {:error, :not_found}

      {:ok, %{status: s, body: b}} ->
        {:error, {s, b}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def delete(id, opts) do
    url = object_url(id, opts)
    headers = Signer.sign_request(:delete, url, %{}, :unsigned, opts)

    case Req.delete(url, request_options(opts, headers: headers)) do
      {:ok, %{status: s}} when s in [200, 204] -> :ok
      {:ok, %{status: s, body: b}} -> {:error, {s, b}}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def url(id, opts) do
    case {opts[:acl], response_params(opts)} do
      {:public_read, []} ->
        {:ok, public_url(id, opts)}

      {_acl, params} ->
        {:ok,
         Signer.presign_url(
           object_url(id, opts),
           opts[:url_expires_in] || opts[:expires_in] || 3600,
           opts,
           params
         )}
    end
  end

  @doc """
  A presigned POST writing exactly `<prefix>/<id>`, at most `:max_size` bytes when given,
  valid `:url_expires_in` seconds (3600 by default).
  """
  @impl true
  def presign_upload(id, opts) do
    bucket = Keyword.fetch!(opts, :bucket)
    prefix = opts[:prefix] || "uploads"
    expires_in = opts[:url_expires_in] || 3600
    bucket_url = build_bucket_url(bucket, opts)

    {url, fields} =
      Signer.presign_post(bucket_url, bucket, "#{prefix}/#{id}", expires_in, opts)

    {:ok, %{url: url, fields: fields}}
  end

  @impl true
  def finalize(id, opts) do
    case opts[:acl] do
      # No target ACL configured — nothing to promote. Buckets with Object
      # Ownership "bucket owner enforced" reject any ACL request, and objects
      # are already created with the bucket default (private) by `put/3`, so
      # the PutObjectAcl call is both redundant and harmful here.
      nil ->
        :ok

      acl ->
        url = "#{object_url(id, opts)}?acl="
        headers = Signer.sign_request(:put, url, acl_header(acl), "", opts)

        case Req.put(url, request_options(opts, headers: headers, body: "")) do
          {:ok, %{status: s}} when s in 200..299 -> :ok
          {:ok, %{status: 404}} -> {:error, :not_found}
          {:ok, %{status: s, body: b}} -> {:error, {s, b}}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp object_url(id, opts) do
    bucket = Keyword.fetch!(opts, :bucket)
    prefix = opts[:prefix] || "uploads"
    "#{build_bucket_url(bucket, opts)}/#{prefix}/#{id}"
  end

  defp public_url(id, opts) do
    object_url(id, opts)
  end

  defp build_bucket_url(bucket, opts) do
    region = opts[:region] || System.get_env("AWS_REGION") || "us-east-1"

    if region == "us-east-1" do
      "https://#{bucket}.s3.amazonaws.com"
    else
      "https://#{bucket}.s3.#{region}.amazonaws.com"
    end
  end

  defp do_put(id, source, opts) do
    url = object_url(id, opts)

    with {:ok, path} <- SourceFile.fetch_local_path(source),
         {:ok, stat} <- File.stat(path) do
      request_headers =
        acl_header(opts[:acl])
        |> Map.merge(content_headers(opts))
        |> Map.put("content-length", Integer.to_string(stat.size))

      headers = Signer.sign_request(:put, url, request_headers, :unsigned, opts)
      body = File.stream!(path, 64 * 1024)

      case Req.put(url, request_options(opts, headers: headers, body: body)) do
        {:ok, %{status: s}} when s in 200..299 -> :ok
        {:ok, %{status: s, body: b}} -> {:error, {s, b}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # S3 server-side copy — no local download needed when source and dest share a bucket.
  defp copy_object(source_id, source_opts, dest_id, dest_opts) do
    dest_url = object_url(dest_id, dest_opts)
    source_bucket = Keyword.fetch!(source_opts, :bucket)
    source_prefix = source_opts[:prefix] || "uploads"
    copy_source = "/#{source_bucket}/#{source_prefix}/#{source_id}"

    copy_headers =
      acl_header(dest_opts[:acl])
      |> Map.merge(content_headers(dest_opts))
      |> Map.put("x-amz-copy-source", copy_source)
      |> Map.put("x-amz-metadata-directive", "REPLACE")

    # Sign with the empty-body hash (correct for CopyObject; body is zero bytes)
    headers = Signer.sign_request(:put, dest_url, copy_headers, "", dest_opts)

    case Req.put(dest_url, request_options(dest_opts, headers: headers, body: "")) do
      {:ok, %{status: s}} when s in 200..299 -> :ok
      {:ok, %{status: s, body: b}} -> {:error, {s, b}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp same_bucket?(source_opts, dest_opts) do
    Keyword.fetch!(source_opts, :bucket) == Keyword.fetch!(dest_opts, :bucket)
  end

  defp request_options(opts, request_opts) do
    Keyword.merge(opts[:req_options] || [], request_opts)
  end

  defp content_headers(opts) do
    %{}
    |> put_header("content-type", opts[:content_type])
    |> put_header("content-disposition", disposition(opts[:content_disposition], opts[:filename]))
  end

  defp put_header(headers, _name, nil), do: headers
  defp put_header(headers, name, value), do: Map.put(headers, name, value)

  defp response_params(opts) do
    for {key, value} <- Keyword.validate!(opts[:response] || [], @response_keys) do
      param = "response-" <> String.replace(to_string(key), "_", "-")
      {param, response_value(key, value, opts[:filename])}
    end
  end

  defp response_value(:content_disposition, mode, filename) when is_atom(mode),
    do: disposition(mode, filename)

  defp response_value(_key, value, _filename), do: value

  defp disposition(nil, _filename), do: nil
  defp disposition(mode, nil), do: to_string(mode)

  # RFC 6266: S3 refuses a header value outside ISO-8859-1 (400 on a presigned URL carrying
  # `’`), and a browser reads raw bytes as Latin-1. An ASCII name goes as is; any other gets an
  # ASCII `filename` fallback (its accents dropped) and its own name in `filename*`, UTF-8.
  defp disposition(mode, filename) do
    name = sanitize_filename(filename)

    case ascii_filename(name) do
      ^name ->
        ~s(#{mode}; filename="#{name}")

      fallback ->
        encoded = URI.encode(name, &URI.char_unreserved?/1)
        ~s(#{mode}; filename="#{fallback}"; filename*=UTF-8''#{encoded})
    end
  end

  defp ascii_filename(name) do
    ascii =
      name
      |> :unicode.characters_to_nfd_binary()
      |> String.replace(~r/[^\x20-\x7e]/u, "")
      |> String.trim()

    if ascii == "", do: "file", else: ascii
  end

  defp sanitize_filename(filename) do
    String.replace(filename, ~r/["\\\x00-\x1f\x7f]/, "")
  end

  defp acl_header(nil), do: %{}
  defp acl_header(:private), do: %{"x-amz-acl" => "private"}
  defp acl_header(:public_read), do: %{"x-amz-acl" => "public-read"}
  defp acl_header(:authenticated_read), do: %{"x-amz-acl" => "authenticated-read"}
  defp acl_header(other), do: %{"x-amz-acl" => to_string(other)}
end
