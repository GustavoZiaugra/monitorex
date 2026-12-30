defmodule Monitorex.Components.Live.Helpers do
  @moduledoc """
  Shared helper functions for LiveView components.
  """

  alias Monitorex.Event

  @doc """
  Formats a timestamp for display.

  Returns:
  - `"-"` for nil or unknown format
  - `"HH:MM:SS"` for valid Unix microsecond timestamps
  - `"Xs ago"` for timestamps that fail conversion (legacy format fallback)
  """
  def format_timestamp(nil), do: "-"

  def format_timestamp(ts) when is_integer(ts) do
    ts
    |> DateTime.from_unix(:microsecond)
    |> case do
      {:ok, dt} -> Calendar.strftime(dt, "%H:%M:%S")
      _ -> "-#{ts}-"
    end
  rescue
    _ -> "#{trunc(ts / 1_000_000)}s ago"
  end

  def format_timestamp(_), do: "-"

  # The query parameters that the pages read. A fixed list, because converting
  # names to atoms would let clients fill the atom table, and because other
  # assigns of a page must not come from the URL.
  @page_params Map.new(
                 ~w(host node route consumer status_class recent_page sort_by sort_dir
                    direction selected search status method show_all)a,
                 &{Atom.to_string(&1), &1}
               )

  @doc """
  Returns the assigns that a page takes from its URL parameters.

  Unknown parameters, empty values, and values that are not strings, such as
  those of `?host[]=a`, are left out.
  """
  @spec page_params(map()) :: %{optional(atom()) => String.t()}
  def page_params(params) do
    for {name, value} when is_binary(value) and value != "" <- params,
        key = @page_params[name],
        into: %{} do
      # Plug checks the query string for invalid UTF-8, but not the path
      {key, Event.valid_utf8(value)}
    end
  end

  @doc """
  Builds the query string that opens a page, such as `"?page=host&host=a%26b"`.

  Parameters that are `nil` or empty are left out.
  """
  @spec page_query(String.t(), keyword()) :: String.t()
  def page_query(page, params) do
    params = Enum.reject(params, fn {_name, value} -> value in [nil, ""] end)
    "?" <> URI.encode_query([{"page", page} | params])
  end

  @doc """
  Builds the link to a detail page. The key, a host or a `"METHOD:/path"` route,
  is encoded as one path segment.
  """
  @spec detail_path(String.t(), String.t(), String.t()) :: String.t()
  def detail_path(mount_prefix, page, key) do
    prefix = if mount_prefix == "/", do: "", else: mount_prefix
    "#{prefix}/#{page}/#{URI.encode(key, &URI.char_unreserved?/1)}"
  end

  @doc """
  Returns the page number to show: `value`, a number or a string from the URL,
  limited to the pages that exist.
  """
  @spec page_number(term(), pos_integer()) :: pos_integer()
  def page_number(value, total_pages) do
    number = parse_integer(value) || 1
    number |> min(total_pages) |> max(1)
  end

  @doc """
  Converts a string to an integer. Returns `nil` for anything else, and for numbers
  that do not fit in 64 bits, which SQLite cannot take.
  """
  @spec parse_integer(term()) :: integer() | nil
  def parse_integer(value) when is_integer(value), do: value

  def parse_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} when abs(number) < 0x8000000000000000 -> number
      _ -> nil
    end
  end

  def parse_integer(_value), do: nil

  @doc """
  Converts a status filter such as `"5xx"` to a status class.
  """
  @spec parse_status_class(term()) :: atom()
  def parse_status_class("2xx"), do: :success
  def parse_status_class("3xx"), do: :redirect
  def parse_status_class("4xx"), do: :client_error
  def parse_status_class("5xx"), do: :server_error
  def parse_status_class(class) when is_atom(class), do: class
  def parse_status_class(_unknown), do: nil

  @doc """
  Returns how many recent events a search of the timeline covers: the size of the
  recent buffer of that direction. SQLite keeps more events than that.
  """
  @spec search_limit(String.t()) :: pos_integer()
  def search_limit("inbound"), do: Application.get_env(:monitorex, :max_recent_inbound, 500)
  def search_limit(_outbound), do: Application.get_env(:monitorex, :max_recent, 500)

  @doc """
  Keeps the events that match the filters of the timeline.

  ## Filters

    * `:search` — text that the host, path, or URL contains, in any case
    * `:status` — name of a status class, such as `"server_error"`
    * `:method` — HTTP method, in any case

  Filters that are `nil` or empty match every event.
  """
  @spec filter_events([map()], map()) :: [map()]
  def filter_events(events, filters) do
    events
    |> filter_by_search(filters[:search] || "")
    |> filter_by_status(filters[:status] || "")
    |> filter_by_method(filters[:method] || "")
  end

  defp filter_by_search(events, ""), do: events

  defp filter_by_search(events, query) do
    q = String.downcase(query)

    Enum.filter(events, fn e ->
      Enum.any?([e.host, e.path, e.full_url], &(&1 && String.contains?(String.downcase(&1), q)))
    end)
  end

  defp filter_by_status(events, ""), do: events

  defp filter_by_status(events, status_class) do
    sc = String.to_existing_atom(status_class)
    Enum.filter(events, fn e -> e.status_class == sc end)
  rescue
    _ -> events
  end

  defp filter_by_method(events, ""), do: events

  defp filter_by_method(events, method) do
    m = String.upcase(method)
    Enum.filter(events, fn e -> e.method && String.upcase(e.method) == m end)
  end

  @doc """
  Returns the CSS class for a status filter chip.

  When `value` matches `current`, returns an active variant. Otherwise returns
  the base class.
  """
  def status_chip_class(value, current) do
    base = "filter-chip"

    if value == current do
      case value do
        "2xx" -> "#{base} active-2xx"
        "3xx" -> "#{base} active-3xx"
        "4xx" -> "#{base} active-4xx"
        "5xx" -> "#{base} active-5xx"
        _ -> "#{base} active"
      end
    else
      base
    end
  end
end
