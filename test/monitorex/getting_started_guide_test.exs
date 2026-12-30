defmodule Monitorex.GettingStartedGuideTest do
  @moduledoc "Compiles the routers of the installation guide and visits its URLs."
  use ExUnit.Case, async: true

  alias Phoenix.Router

  @guide File.read!("guides/getting_started.md")

  defp router_block do
    [_, block] = Regex.run(~r/### `lib\/my_app_web\/router\.ex`\n\n```elixir\n(.*?)```/s, @guide)
    block
  end

  defp blocks do
    for [_, block] <- Regex.scan(~r/```elixir\n(.*?)```/s, @guide), do: block
  end

  defp compile(module, body) do
    Code.compile_string("""
    defmodule #{inspect(module)} do
      use Phoenix.Router
      import Phoenix.LiveView.Router
      import Monitorex.Router

      pipeline :monitoring do
        plug :accepts, ["html"]
      end

      pipeline :api do
        plug :accepts, ["json"]
      end

    #{body}
    end
    """)

    module
  end

  defp target(router, path, host) do
    case Router.route_info(router, "GET", path, host) do
      %{plug: plug} -> plug
      :error -> nil
    end
  end

  test "the URLs of the dedicated host work" do
    [scope] = Regex.run(~r/  scope "\/", host: .*?\n  end\n/s, router_block())
    router = compile(__MODULE__.HostRouter, scope)

    for [_, host, path] <-
          Regex.scan(~r{https?://([\w.]*monitoring\.[\w.]+)(?::4000)?(/[\w/]*)}, @guide) do
      assert {path, plug} = {path, target(router, path, host)}
      expected = if path =~ "health", do: Monitorex.HealthPlug, else: Phoenix.LiveView.Plug
      assert {host, path, expected} == {host, path, plug}
    end

    assert @guide =~ "http://monitoring.localhost:4000/monitorex/health"
  end

  test "the URLs of the path prefix work, and the API is reachable" do
    [mount] = Enum.filter(blocks(), &(&1 =~ ~r/\Ascope "\/monitoring" do/))
    [api] = Enum.filter(blocks(), &(&1 =~ "Monitorex.ApiPlug"))

    router =
      compile(
        __MODULE__.PrefixRouter,
        api <> if(api =~ "http_dashboard api_path: false\nend", do: "", else: mount)
      )

    assert target(router, "/monitoring", "localhost") == Phoenix.LiveView.Plug
    assert @guide =~ "curl http://localhost:4000/monitoring/monitorex/health"
    assert target(router, "/monitoring/monitorex/health", "localhost") == Monitorex.HealthPlug

    for path <- ~w(/monitoring/api/hosts /monitoring/api/health /monitoring/api/events/123) do
      assert {path, Monitorex.ApiPlug} == {path, target(router, path, "localhost")}
    end
  end
end
