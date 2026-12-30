defmodule Monitorex.Event do
  @moduledoc """
  Represents a monitored HTTP event (inbound or outbound).

  Contains all relevant fields for recording and displaying HTTP telemetry data
  collected from Tesla, Finch, and Phoenix telemetry events.
  """

  defstruct [
    :source,
    :direction,
    :method,
    :host,
    :path,
    :full_url,
    :status,
    :status_class,
    :duration_ms,
    :consumer,
    :error,
    :timestamp,
    :dedup_key,
    :request_headers,
    :response_headers,
    :request_body,
    :response_body,
    :slow
  ]

  @type t :: %__MODULE__{
          source: atom(),
          direction: :inbound | :outbound,
          method: String.t(),
          host: String.t() | nil,
          path: String.t() | nil,
          full_url: String.t() | nil,
          status: non_neg_integer() | nil,
          status_class: atom(),
          duration_ms: float(),
          consumer: String.t() | nil,
          error: String.t() | nil,
          timestamp: integer(),
          dedup_key: term(),
          request_headers: [{atom() | String.t(), String.t()}] | nil,
          response_headers: [{atom() | String.t(), String.t()}] | nil,
          request_body: binary() | nil,
          response_body: binary() | nil,
          slow: boolean() | nil
        }

  @doc """
  Classifies an HTTP status code into a status class atom.

  ## Examples

      iex> Monitorex.Event.classify_status(200)
      :success

      iex> Monitorex.Event.classify_status(301)
      :redirect

      iex> Monitorex.Event.classify_status(404)
      :client_error

      iex> Monitorex.Event.classify_status(500)
      :server_error

  """
  @spec classify_status(status :: integer()) ::
          :success | :redirect | :client_error | :server_error | :default
  def classify_status(status) when status >= 200 and status < 300, do: :success
  def classify_status(status) when status >= 300 and status < 400, do: :redirect
  def classify_status(status) when status >= 400 and status < 500, do: :client_error
  def classify_status(status) when status >= 500, do: :server_error
  def classify_status(_), do: :default

  @doc """
  Returns whether the event counts as an error.

  True for HTTP statuses of 400 and above, and for requests that failed without
  a response (refused connections, timeouts), which have no status.

  ## Examples

      iex> Monitorex.Event.error?(%Monitorex.Event{status: 503})
      true

      iex> Monitorex.Event.error?(%Monitorex.Event{status: nil, status_class: :server_error})
      true

      iex> Monitorex.Event.error?(%Monitorex.Event{status: 200, status_class: :success})
      false

  """
  @spec error?(struct()) :: boolean()
  def error?(%__MODULE__{status: status}) when is_integer(status) and status >= 400, do: true
  def error?(%__MODULE__{status_class: class}), do: class in [:client_error, :server_error]

  @doc """
  Converts a time value from the native time unit to milliseconds as a float.

  ## Examples

      iex> Monitorex.Event.duration_ms(1_000_000)
      1.0

      iex> Monitorex.Event.duration_ms(0)
      0.0

  """
  @spec duration_ms(time :: integer()) :: float()
  def duration_ms(time) when is_integer(time) do
    time / System.convert_time_unit(1, :millisecond, :native)
  end

  @doc """
  Normalizes a method atom (or string) to an uppercase string.

  Tesla and Finch pass method as atoms (`:get`, `:post`); this converts
  them to the conventional uppercase form (`"GET"`, `"POST"`).

  ## Examples

      iex> Monitorex.Event.normalize_method(:get)
      "GET"

      iex> Monitorex.Event.normalize_method(:post)
      "POST"

      iex> Monitorex.Event.normalize_method("GET")
      "GET"

  """
  @spec normalize_method(method :: atom() | String.t()) :: String.t()
  def normalize_method(method) when is_atom(method) do
    method |> Atom.to_string() |> String.upcase()
  end

  def normalize_method(method) when is_binary(method) do
    String.upcase(method)
  end

  @doc false
  # Everything that a client sends can hold bytes that are not UTF-8, and then the
  # event could neither be encoded as JSON nor sent to a LiveView. Bodies are kept,
  # because binary data is legitimate there.
  @spec sanitize(event :: t()) :: t()
  def sanitize(%__MODULE__{} = event) do
    %{
      event
      | method: valid_utf8(event.method),
        host: valid_utf8(event.host),
        path: valid_utf8(event.path),
        full_url: valid_utf8(event.full_url),
        consumer: valid_utf8(event.consumer),
        error: valid_utf8(event.error),
        request_headers: valid_headers(event.request_headers),
        response_headers: valid_headers(event.response_headers)
    }
  end

  defp valid_headers(headers) when is_list(headers) do
    Enum.map(headers, fn
      {name, value} -> {valid_utf8(name), valid_utf8(value)}
      other -> other
    end)
  end

  defp valid_headers(headers), do: headers

  @doc false
  # `String.replace_invalid/1` needs Elixir 1.16. This replaces a run of invalid
  # bytes with one replacement character. Values that are not strings are returned
  # as they are.
  @spec valid_utf8(value :: value) :: value when value: term()
  def valid_utf8(value) when is_binary(value) do
    if String.valid?(value) do
      value
    else
      value
      |> String.chunk(:valid)
      |> Enum.map_join(&if(String.valid?(&1), do: &1, else: "\uFFFD"))
    end
  end

  def valid_utf8(value), do: value

  @doc false
  # Cuts text between characters, because a part of one is not valid UTF-8. Other
  # data is cut at exactly `max` bytes.
  @spec truncate_body(body :: binary() | nil, max :: non_neg_integer()) :: binary() | nil
  def truncate_body(nil, _max), do: nil
  def truncate_body(body, max) when is_binary(body) and byte_size(body) <= max, do: body

  def truncate_body(body, max) when is_binary(body),
    do: body |> binary_part(0, max) |> drop_partial_character()

  @doc false
  @spec drop_partial_character(text :: binary()) :: binary()
  def drop_partial_character(text) do
    case :unicode.characters_to_binary(text) do
      {:incomplete, complete, _rest} -> complete
      _ -> text
    end
  end

  @doc """
  Extracts the host from a `URI.t()` struct or a URL string.

  ## Examples

      iex> Monitorex.Event.extract_host(%URI{host: "example.com"})
      "example.com"

      iex> Monitorex.Event.extract_host("https://api.example.com/path")
      "api.example.com"

      iex> Monitorex.Event.extract_host(%URI{host: nil})
      nil

  """
  @spec extract_host(uri_or_url :: URI.t() | String.t()) :: String.t() | nil
  def extract_host(%URI{host: host}), do: host

  def extract_host(url) when is_binary(url) do
    url |> URI.parse() |> Map.get(:host)
  end
end
