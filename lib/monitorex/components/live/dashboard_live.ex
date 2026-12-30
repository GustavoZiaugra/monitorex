# DashboardLive routes to many page modules; aliases are all required.
# credo:disable-for-next-line Credo.Check.Refactor.ModuleDependencies
defmodule Monitorex.DashboardLive do
  @moduledoc """
  Root LiveView for the Monitorex dashboard.

  Delegates rendering to the appropriate page component based on URL params.
  Handles automatic 2-second refresh when the socket is connected.

  ## Pages

    * `outbound` → OutboundOverviewPage
    * `outbound_recent` → OutboundRecentPage
    * `host` → HostDetailPage
    * `inbound` → InboundOverviewPage
    * `inbound_consumers` → InboundConsumersPage
    * `inbound_recent` → InboundRecentPage
    * `route` → RouteDetailPage
  """
  use Phoenix.LiveView

  alias Monitorex.Authentication
  alias Monitorex.Components.Live
  alias Monitorex.Components.Live.Helpers

  @pages %{
    "outbound" => Live.OutboundOverviewPage,
    "outbound_recent" => Live.OutboundRecentPage,
    "host" => Live.HostDetailPage,
    "inbound" => Live.InboundOverviewPage,
    "inbound_consumers" => Live.InboundConsumersPage,
    "inbound_recent" => Live.InboundRecentPage,
    "route" => Live.RouteDetailPage,
    "timeline" => Live.TimelinePage,
    "alerts" => Live.AlertsPage
  }

  @default_page "outbound"

  @impl true
  def mount(params, _session, socket) do
    socket = resolve_and_assign(socket, params)

    if connected?(socket) do
      Process.send_after(self(), :refresh, 2000)
    end

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket = resolve_and_assign(socket, params)
    {:noreply, socket}
  end

  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, 2000)

    with_access(socket, fn socket ->
      page_assigns = put_read_only(socket.assigns.page_assigns, socket)

      # Runs update/2 of the page, which queries the storage again. The assigns of
      # this LiveView do not change, so rendering alone would do nothing.
      send_update(self(), socket.assigns.page, Map.put(page_assigns, :id, "page"))
      assign(socket, :page_assigns, page_assigns)
    end)
  end

  @impl true
  def handle_info({:navigate, path}, socket) do
    to = navigate_to(socket, path)
    {:noreply, push_navigate(socket, to: to)}
  end

  # For text fields: the page is not mounted again, so the field keeps its focus
  # while the visitor types
  @impl true
  def handle_info({:patch, path}, socket) do
    with_access(socket, &push_patch(&1, to: navigate_to(&1, path)))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <.live_component id="page" module={@page} {@page_assigns} />
    """
  end

  @doc false
  def get_pages, do: @pages

  @doc false
  def default_page, do: @default_page

  @doc false
  def resolve_page(params) do
    case params do
      %{"page" => page, "host" => key}
      when page in ["host", "route"] and is_binary(key) and key != "" ->
        page

      # A detail page has to know which host or route to show
      %{"page" => page} when page in ["host", "route"] ->
        @default_page

      %{"page" => page} when is_binary(page) ->
        if Map.has_key?(@pages, page), do: page, else: @default_page

      %{} ->
        @default_page
    end
  end

  @doc false
  def build_page_assigns(params, "route") do
    params
    |> Helpers.page_params()
    |> normalize_route_param()
  end

  @doc false
  def build_page_assigns(params, _page_name) do
    Helpers.page_params(params)
  end

  # An open page must not show new data to a user whose access has ended
  defp with_access(socket, fun) do
    case Authentication.check_access(socket) do
      {:cont, socket} -> {:noreply, fun.(socket)}
      {:halt, socket} -> {:noreply, socket}
    end
  end

  defp resolve_and_assign(socket, params) do
    page_name = resolve_page(params)
    component = Map.get(@pages, page_name, @pages[@default_page])

    # After the URL parameters, so that they cannot replace these values
    page_assigns =
      build_page_assigns(params, page_name)
      |> Map.put(:mount_prefix, mount_prefix(socket))
      |> put_read_only(socket)

    socket
    |> assign(:page, component)
    |> assign(:page_name, page_name)
    |> assign(:page_assigns, page_assigns)
  end

  defp normalize_route_param(assigns) do
    case assigns do
      %{host: route_key} ->
        assigns
        |> Map.put(:route, route_key)
        |> Map.delete(:host)

      _ ->
        assigns
    end
  end

  defp put_read_only(page_assigns, %{assigns: %{read_only: true}}) do
    Map.put(page_assigns, :read_only, true)
  end

  defp put_read_only(page_assigns, _socket), do: Map.delete(page_assigns, :read_only)

  defp mount_prefix(socket) do
    Map.get(socket.assigns, :mount_prefix, "/")
  end

  # Component events send either a bare query string ("?page=timeline&...") or
  # a root-relative path ("/host/:host"). Both must be prefixed with the
  # dashboard mount prefix so navigation stays inside the mounted scope
  # instead of leaving the dashboard.
  defp navigate_to(socket, path) do
    prefix = Map.get(socket.assigns, :mount_prefix, "/")

    cond do
      String.starts_with?(path, "?") ->
        prefix <> path

      String.starts_with?(path, "/") ->
        if prefix == "/", do: path, else: prefix <> path

      true ->
        path
    end
  end
end
