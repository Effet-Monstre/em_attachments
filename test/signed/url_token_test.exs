defmodule EmAttachments.UrlTokenTest do
  @moduledoc "With tracking, a URL reaches a file only while a record holds it."
  use ExUnit.Case, async: false

  @moduletag :db

  import EmAttachments.Ecto

  alias EmAttachments.Test.{BasicUploader, DbUser, Fixtures, Repo}

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    original_config = EmAttachments.Config.all()
    Application.put_env(:em_attachments, :config, Keyword.put(original_config, :repo, Repo))
    on_exit(fn -> Application.put_env(:em_attachments, :config, original_config) end)
    :ok
  end

  test "held by a record, then released" do
    {:ok, file} = BasicUploader.upload(%{path: Fixtures.png_path(), filename: "a.png"})
    token = BasicUploader.url_token(file)

    # Not claimed yet: no record holds it.
    assert BasicUploader.verify_url_token(token) == {:error, :not_found}

    {:ok, user} =
      %{"name" => "user", "avatar" => BasicUploader.sign(file)}
      |> DbUser.changeset()
      |> cast_attachments([:avatar])
      |> Repo.insert()

    assert {:ok, %{id: id}, nil} = BasicUploader.verify_url_token(token)
    assert id == file.id

    # Finalized by the Sweeper: still held, still reached.
    EmAttachments.Sweeper.sweep(Repo)
    assert {:ok, %{id: ^id}, nil} = BasicUploader.verify_url_token(token)

    :ok = release(Repo, [user.avatar])
    assert BasicUploader.verify_url_token(token) == {:error, :not_found}
  end

  test "a file held before its row was kept is tracked again by hold/2" do
    {:ok, file} = BasicUploader.upload(%{path: Fixtures.png_path(), filename: "b.png"})
    {:ok, other} = BasicUploader.upload(%{path: Fixtures.png_path(), filename: "c.png"})
    token = BasicUploader.url_token(file)
    assert BasicUploader.verify_url_token(token) == {:error, :not_found}

    # 0.4.0's Sweeper deleted the rows of what records hold.
    :ok = EmAttachments.Upload.delete_asset(Repo, file.id)

    :ok = hold(Repo, [file, nil])
    assert {:ok, %{id: id}, nil} = BasicUploader.verify_url_token(token)
    assert id == file.id

    # Again: nothing changes.
    :ok = hold(Repo, [file])
    assert {:ok, _file, nil} = BasicUploader.verify_url_token(token)

    # Uploaded and never claimed, then attached without a claim: held too.
    :ok = hold(Repo, [other])
    assert {:ok, _file, nil} = BasicUploader.verify_url_token(BasicUploader.url_token(other))
  end
end
