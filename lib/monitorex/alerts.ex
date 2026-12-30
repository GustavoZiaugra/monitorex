# Alerts coordinates multiple notifier backends; aliases are required.
# credo:disable-for-next-line Credo.Check.Refactor.ModuleDependencies
defmodule Monitorex.Alerts do
  @moduledoc """
  Threshold-based alert evaluation for Monitorex.

  Runs during the Collector cleanup cycle and fires notifiers when
  metrics exceed configured thresholds.  Debounce prevents repeated
  alerts within a configurable `min_interval`.

  Alerts watch the outbound requests, separately for each host. They work with
  every storage backend.

  ## Configuration

      config :monitorex, :alerts, [
        %{
          name: "High error rate",
          metric: :error_rate,
          op: :gt,
          threshold: 0.05,
          window_seconds: 300,
          min_interval_seconds: 300,
          notifiers: [
            webhook: "https://hooks.example.com/alerts",
            slack: "https://hooks.slack.com/services/...",
            discord: "https://discord.com/api/webhooks/...",
            email: "ops@example.com"
          ]
        }
      ]

  The keys of a rule:

    * `:name` — shown in the alerts. Use a different name for each rule
    * `:metric` — see below. `:condition` is accepted as another name for this key
    * `:threshold` — the limit. Required, except for `:host_down`
    * `:op` — `:gt` (default) or `:lt`
    * `:window_seconds` — the metric covers the requests of the last
      `:window_seconds` (default: 300), measured in steps of 5 seconds
    * `:min_interval_seconds` — time until the same alert can fire again for the same
      host. The default is the `:alert_min_interval_seconds` configuration, or 300
    * `:notifiers` — where to send the alert. Without this key, alerts go to the
      notifiers that are configured for all rules. An empty list sends nothing

  A rule that is not valid is ignored, with a warning in the log.

  ## Supported metrics

    * `:error_rate` — host-level error rate (errors / requests, float 0.0–1.0)
    * `:avg_latency_ms` — host-level average latency in ms, also available as
      `:high_latency`
    * `:p99_latency_ms` — host-level p99 latency in ms (accurate to about 1%),
      from ten requests in the window
    * `:requests_per_min` — host-level request rate
    * `:host_down` — no events from a host for `window_seconds`

  `:host_down` does not use `:op` and `:threshold`. It can only watch hosts that
  received a request since the application started, and it also fires for a host that
  your application no longer calls. It stops when `:endpoint_ttl` (1 hour) has
  passed after the window.

  ## Supported operators

    * `:gt` — greater than threshold
    * `:lt` — less than threshold

  ## Notifiers

  Settings for all rules that have no `:notifiers`:

      config :monitorex, :slack_webhook_url, "https://hooks.slack.com/services/..."
      config :monitorex, :discord_webhook_url, "https://discord.com/api/webhooks/..."

      # Sends an email if it contains :to
      config :monitorex, :smtp,
        relay: "smtp.example.com",
        username: "alerts@example.com",
        password: "secret",
        from: "monitorex@example.com",
        to: ["oncall@example.com"]

  Email needs the `:gen_smtp` package, see `Monitorex.Notifiers.Email`. The other
  notifiers need no package. They use `:hackney` if your application has it. A
  `:webhook` receives the alert as a JSON object.

  ## Snooze

  An alert that is snoozed in the dashboard or with `Monitorex.AlertHistory.snooze/2`
  does not fire for the same rule and host until the snooze ends.

  ## Runtime API

    * `list_rules/0` — list current alert rules
    * `add_rule/1` — add a rule at runtime
    * `remove_rule/1` — remove by name

  Changes at runtime are lost when the application restarts.
  """

  use GenServer

  require Logger

  alias Monitorex.AlertHistory
  alias Monitorex.Alerts.Rule
  alias Monitorex.Alerts.Window
  alias Monitorex.Notifiers.Discord
  alias Monitorex.Notifiers.Email
  alias Monitorex.Notifiers.HTTP
  alias Monitorex.Notifiers.Slack

  # {{alert_name, host}, time from which the alert may fire again}
  @debounce_table :monitorex_alert_debounce

  # {:runtime, added rules, names of removed rules} and {{:warned, name, reason}}
  @rules_table :monitorex_alert_rules

  # Traffic of this time is kept, so that a rule added at runtime has data
  @min_window_seconds 300

  # ── Public API ──

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @doc "List all current alert rules (config + runtime)."
  @spec list_rules() :: [map()]
  def list_rules do
    GenServer.call(__MODULE__, :list_rules)
  end

  @doc "Add an alert rule at runtime. It replaces a rule with the same name."
  @spec add_rule(map()) :: :ok
  def add_rule(rule) do
    GenServer.call(__MODULE__, {:add_rule, rule})
  end

  @doc """
  Remove an alert rule by name, whether it was added at runtime or configured.

  A configured rule is active again after a restart of the application.
  """
  @spec remove_rule(String.t() | atom()) :: :ok | :not_found
  def remove_rule(name) do
    GenServer.call(__MODULE__, {:remove_rule, name})
  end

  @doc """
  Evaluate all current alert rules against the recent traffic.

  Returns a list of triggered alert maps (or empty list).
  Only fires alerts that haven't fired within their `min_interval_seconds` and are
  not snoozed.
  """
  @spec evaluate() :: [map()]
  def evaluate do
    now = System.system_time(:second)
    rules = Enum.flat_map(current_rules(), &valid_rule/1)
    snoozed = AlertHistory.snoozed(now)

    alerts =
      for rule <- rules,
          alert <- evaluate_rule(rule, now),
          not MapSet.member?(snoozed, {alert.alert_name, alert.host}),
          debounce?(alert, rule.min_interval_seconds, now),
          do: alert

    prune_debounce(now)
    Window.prune(longest_window(rules), now)

    Enum.each(alerts, &record_and_fire/1)
    alerts
  end

  # ── GenServer callbacks ──

  @impl true
  def init(_opts) do
    create_table(@debounce_table)
    create_table(@rules_table)
    Window.create_tables()
    {:ok, %{}}
  end

  @impl true
  def handle_call(:list_rules, _from, state) do
    {:reply, current_rules(), state}
  end

  @impl true
  def handle_call({:add_rule, rule}, _from, state) do
    {added, removed} = runtime_changes()
    put_runtime_changes([rule | reject_name(added, Rule.name(rule))], removed)
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:remove_rule, name}, _from, state) do
    name = Rule.name(name)

    if Enum.any?(current_rules(), &(rule_name(&1) == name)) do
      {added, removed} = runtime_changes()
      configured? = Enum.any?(configured_rules(), &(rule_name(&1) == name))
      removed = if configured?, do: Enum.uniq([name | removed]), else: removed
      put_runtime_changes(reject_name(added, name), removed)
      {:reply, :ok, state}
    else
      {:reply, :not_found, state}
    end
  end

  # ── Rules ──

  # The configured rules, without those that were replaced or removed at runtime.
  # The Collector reads them from the table, so that it does not depend on a call.
  defp current_rules do
    {added, removed} = runtime_changes()
    hidden = removed ++ Enum.map(added, &rule_name/1)
    added ++ Enum.reject(configured_rules(), &(rule_name(&1) in hidden))
  end

  defp configured_rules, do: List.wrap(Application.get_env(:monitorex, :alerts))

  defp runtime_changes do
    with true <- :ets.whereis(@rules_table) != :undefined,
         [{:runtime, added, removed}] <- :ets.lookup(@rules_table, :runtime) do
      {added, removed}
    else
      _ -> {[], []}
    end
  end

  defp put_runtime_changes(added, removed) do
    :ets.insert(@rules_table, {:runtime, added, removed})
  end

  defp reject_name(rules, name), do: Enum.reject(rules, &(rule_name(&1) == name))

  defp rule_name(%{} = rule), do: Rule.name(rule)
  defp rule_name(_not_a_rule), do: nil

  defp valid_rule(rule) do
    case Rule.normalize(rule) do
      {:ok, rule} ->
        [%{rule | notifiers: rule.notifiers || default_notifiers()}]

      {:error, reason} ->
        warn_once(rule_name(rule), reason)
        []
    end
  end

  # Rules are checked every few seconds, so report each problem once
  defp warn_once(name, reason) do
    if :ets.whereis(@rules_table) == :undefined or
         :ets.insert_new(@rules_table, {{:warned, name, reason}}) do
      Logger.warning("Monitorex: the alert rule #{inspect(name)} is ignored: #{reason}")
    end
  end

  defp default_notifiers do
    notifiers = [
      slack: Application.get_env(:monitorex, :slack_webhook_url),
      discord: Application.get_env(:monitorex, :discord_webhook_url),
      email: Email.default_recipients()
    ]

    Enum.reject(notifiers, fn {_kind, config} -> config in [nil, "", []] end)
  end

  defp longest_window(rules) do
    rules |> Enum.map(& &1.window_seconds) |> Enum.max(fn -> 0 end) |> max(@min_window_seconds)
  end

  # ── Evaluation ──

  defp evaluate_rule(%{metric: :host_down} = rule, now) do
    for {host, last_seen} <- Window.hosts(), now - last_seen > rule.window_seconds do
      elapsed = now - last_seen
      build_alert(rule, host, elapsed, "no events for #{elapsed}s")
    end
  end

  defp evaluate_rule(rule, now) do
    for {host, value} <- Window.values(rule.metric, rule.window_seconds, now),
        compare(value, rule.op, rule.threshold) do
      reason =
        "#{rule.metric}=#{format_value(value)} exceeds #{rule.op} #{format_value(rule.threshold)}"

      build_alert(rule, host, value, reason)
    end
  end

  defp compare(value, :gt, threshold), do: value > threshold
  defp compare(value, :lt, threshold), do: value < threshold

  defp build_alert(rule, host, value, reason) do
    %{
      alert_name: rule.name,
      host: host,
      value: value,
      threshold: rule.threshold,
      operator: rule.op,
      reason: reason,
      timestamp: System.system_time(:second),
      notifiers: rule.notifiers,
      metric: rule.metric,
      status: :firing,
      acknowledged_at: nil,
      snoozed_until: nil,
      # The key in the history. The time alone is not unique, because many alerts can
      # fire in one microsecond.
      id: System.system_time(:microsecond) + System.unique_integer([:positive, :monotonic])
    }
  end

  # ── Debounce ──

  defp debounce?(alert, min_interval, now) do
    create_table(@debounce_table)
    key = {alert.alert_name, alert.host}

    case :ets.lookup(@debounce_table, key) do
      [{^key, next}] when now < next ->
        false

      _ ->
        :ets.insert(@debounce_table, {key, now + min_interval})
        true
    end
  end

  defp prune_debounce(now) do
    if :ets.whereis(@debounce_table) != :undefined do
      :ets.select_delete(@debounce_table, [{{:_, :"$1"}, [{:"=<", :"$1", now}], [true]}])
    end
  end

  # ── Record & Fire ──

  defp record_and_fire(alert) do
    # Record in history (best-effort if GenServer not running)
    try do
      AlertHistory.record_alert(alert)
    catch
      :exit, {:noproc, _} -> :ok
    end

    Enum.each(alert.notifiers, fn {kind, config} ->
      Task.start(fn -> notify(kind, config, alert) end)
    end)
  end

  defp notify(kind, config, alert) do
    case kind do
      :webhook -> HTTP.post_json(config, sanitize_alert(alert), "Webhook")
      :slack -> Slack.notify(alert, config)
      :discord -> Discord.notify(alert, config)
      :email -> Email.notify(alert, config)
      _ -> Logger.warning("Monitorex: unknown alert notifier #{inspect(kind)}")
    end
  catch
    # Without the configuration, which can contain a secret
    class, reason ->
      Logger.warning(
        "The #{inspect(kind)} notifier failed: #{Exception.format_banner(class, reason)}"
      )
  end

  # ── Helpers ──

  defp create_table(table) do
    if :ets.whereis(table) == :undefined, do: :ets.new(table, [:public, :named_table, :set])
  end

  defp sanitize_alert(alert) do
    Map.drop(alert, [:notifiers, :status, :acknowledged_at, :snoozed_until, :id])
  end

  defp format_value(v) when is_float(v), do: :erlang.float_to_binary(v, decimals: 4)
  defp format_value(v), do: to_string(v)
end
