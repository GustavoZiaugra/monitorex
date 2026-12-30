defmodule Monitorex.StorageBackends do
  @moduledoc """
  Runs a test with one of the storage backends, starting without data.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Monitorex.LiveComponentFixtures

  @doc """
  Configures `backend` until the end of the test. SQLite gets a new directory.
  """
  @spec use_backend(module()) :: :ok
  def use_backend(backend) do
    LiveComponentFixtures.reset_ets_tables()
    use_sqlite_path(Path.join(temporary_directory(), "monitorex.db"))
    Application.put_env(:monitorex, :storage_backend, backend)
    on_exit(fn -> Application.delete_env(:monitorex, :storage_backend) end)
  end

  @doc """
  Configures the path of the SQLite database until the end of the test.
  """
  @spec use_sqlite_path(Path.t()) :: :ok
  def use_sqlite_path(path) do
    Application.put_env(:monitorex, :sqlite_path, path)
    on_exit(fn -> Application.delete_env(:monitorex, :sqlite_path) end)
  end

  @doc """
  Creates a directory that is removed at the end of the test.
  """
  @spec temporary_directory() :: Path.t()
  def temporary_directory do
    name = "monitorex_#{System.pid()}_#{System.unique_integer([:positive])}"
    path = Path.join(System.tmp_dir!(), name)
    File.mkdir_p!(path)
    on_exit(fn -> remove(path) end)
    path
  end

  # SQLite deletes files too, when the process of the last connection has ended
  defp remove(path, attempts \\ 20) do
    with {:error, _reason, _file} when attempts > 0 <- File.rm_rf(path) do
      Process.sleep(10)
      remove(path, attempts - 1)
    end
  end
end
