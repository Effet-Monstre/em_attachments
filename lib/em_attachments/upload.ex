if Code.ensure_loaded?(Ecto.Schema) do
  defmodule EmAttachments.Upload do
    @moduledoc false

    use Ecto.Schema
    import Ecto.Changeset
    import Ecto.Query

    @primary_key {:id, :id, autogenerate: true}

    # Compile-time table name is the flat default. All queries override both the
    # source table and schema prefix at runtime via em_source/0 and em_prefix/0,
    # so this value is only used if someone inspects the struct metadata directly.
    @em_config Application.compile_env(:em_attachments, :config, [])
    schema Keyword.get(@em_config, :table_name, "em_attachments_uploads") do
      field(:asset_id, :string)
      field(:uploader, :string)
      field(:serialized, :string)
      field(:status, :string, default: "pending")
      field(:expires_at, :utc_datetime_usec)
      timestamps(updated_at: false)
    end

    def insert_pending(nil, _attrs), do: :ok

    def insert_pending(repo, attrs) do
      %__MODULE__{}
      |> Ecto.put_meta(source: em_source(), prefix: em_prefix())
      |> cast(attrs, [:asset_id, :uploader, :serialized, :status, :expires_at])
      |> validate_required([:asset_id, :uploader, :serialized, :expires_at])
      |> repo.insert()
    end

    def upsert_pending(nil, _attrs), do: :ok

    def upsert_pending(repo, attrs) do
      %__MODULE__{}
      |> Ecto.put_meta(source: em_source(), prefix: em_prefix())
      |> cast(attrs, [:asset_id, :uploader, :serialized, :status, :expires_at])
      |> validate_required([:asset_id, :uploader, :serialized, :expires_at])
      |> repo.insert(
        on_conflict: [set: [status: "pending", expires_at: attrs[:expires_at]]],
        conflict_target: :asset_id
      )
    end

    def mark_permanent(nil, _asset_id), do: :ok

    def mark_permanent(repo, asset_id) do
      repo.update_all(
        from(u in {em_source(), __MODULE__}, where: u.asset_id == ^asset_id),
        [set: [status: "permanent"]],
        prefix: em_prefix()
      )

      :ok
    end

    @doc """
    The serialized file of an asset a record holds (`permanent`, or `held` once the Sweeper
    finalized it), or nil.
    """
    def permanent(repo, asset_id, uploader) do
      repo.one(
        from(u in {em_source(), __MODULE__},
          where:
            u.asset_id == ^asset_id and u.uploader == ^uploader and
              u.status in ["permanent", "held"],
          select: u.serialized
        ),
        prefix: em_prefix()
      )
    end

    @doc """
    Claims a pending file for the record about to hold it: `pending` and not yet expired
    becomes `permanent`. `:error` when no such row: already claimed, released, or expired, so
    one upload is held by one record. Without a repo there is nothing to claim.
    """
    def claim(nil, _asset_id), do: :ok

    def claim(repo, asset_id) do
      now = DateTime.utc_now()

      {count, _} =
        repo.update_all(
          from(u in {em_source(), __MODULE__},
            where: u.asset_id == ^asset_id and u.status == "pending" and u.expires_at > ^now
          ),
          [set: [status: "permanent"]],
          prefix: em_prefix()
        )

      if count == 1, do: :ok, else: :error
    end

    @doc "Forgets an asset's tracking row (an upload slot completed into another asset)."
    def delete_asset(nil, _asset_id), do: :ok

    def delete_asset(repo, asset_id) do
      repo.delete_all(
        from(u in {em_source(), __MODULE__}, where: u.asset_id == ^asset_id),
        prefix: em_prefix()
      )

      :ok
    end

    def expired_pending(repo, limit) do
      now = DateTime.utc_now()

      repo.all(
        from(u in {em_source(), __MODULE__},
          where: u.status == "pending" and u.expires_at < ^now,
          limit: ^limit
        ),
        prefix: em_prefix()
      )
    end

    def all_permanent(repo, limit) do
      repo.all(
        from(u in {em_source(), __MODULE__},
          where: u.status == "permanent",
          limit: ^limit
        ),
        prefix: em_prefix()
      )
    end

    @doc """
    A permanent row finalized by the Sweeper: kept as `held`, the record of what a record holds,
    which a file's URL is checked against (`EmAttachments.Uploader.Pipeline.verify_url_token/2`)
    until the file is released.
    """
    def mark_held(repo, id) do
      repo.update_all(
        from(u in {em_source(), __MODULE__}, where: u.id == ^id),
        [set: [status: "held"]],
        prefix: em_prefix()
      )

      :ok
    end

    @doc """
    Tracks a file a record holds as `held`: its row made again (a file stored before the rows
    were kept), or turned from `pending` (uploaded, never claimed). A `permanent` row is left
    for the Sweeper to finalize.
    """
    def hold(nil, _attrs), do: :ok

    def hold(repo, attrs) do
      %__MODULE__{}
      |> Ecto.put_meta(source: em_source(), prefix: em_prefix())
      |> cast(Map.merge(attrs, %{status: "held", expires_at: DateTime.utc_now()}), [
        :asset_id,
        :uploader,
        :serialized,
        :status,
        :expires_at
      ])
      |> validate_required([:asset_id, :uploader, :serialized])
      |> repo.insert(
        on_conflict:
          from(u in {em_source(), __MODULE__},
            where: u.status == "pending",
            update: [set: [status: "held"]]
          ),
        conflict_target: :asset_id,
        # Already held (or permanent): nothing to change, which Ecto reports as stale.
        allow_stale: true
      )

      :ok
    end

    def delete_row(repo, id) do
      repo.delete_all(
        from(u in {em_source(), __MODULE__}, where: u.id == ^id),
        prefix: em_prefix()
      )

      :ok
    end

    defp em_source, do: EmAttachments.Config.table_name()
    defp em_prefix, do: EmAttachments.Config.schema_name()
  end
end
