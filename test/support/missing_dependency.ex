defmodule Monitorex.MissingDependency do
  @moduledoc """
  Makes an optional dependency unavailable for one test, as in an application
  that did not add it.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc "Unloads all modules of `app` and removes it from the code path until the test ends."
  def hide(app) do
    path = app |> :code.lib_dir() |> Path.join("ebin") |> String.to_charlist()
    {:ok, modules} = :application.get_key(app, :modules)

    true = :code.del_path(path)

    Enum.each(modules, fn module ->
      :code.purge(module)
      :code.delete(module)
      :code.purge(module)
    end)

    on_exit(fn -> true = :code.add_pathz(path) end)
  end
end
