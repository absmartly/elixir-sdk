# ABsmartly Elixir SDK

The official Elixir SDK for [ABsmartly](https://www.absmartly.com) - A/B testing and feature flagging platform.

## Compatibility

The ABsmartly Elixir SDK is compatible with Elixir 1.17+ and Erlang/OTP 27+ (its HTTP client, hackney, depends on `quic`, which requires OTP 27). It provides both synchronous and asynchronous context creation for variant assignment and goal tracking. The Context is implemented as a GenServer process.

## Installation

Add `absmartly` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:absmartly, "~> 1.1"}
  ]
end
```

Then run:

```bash
mix deps.get
```

The context fetch asks for a gzip-compressed response and decodes it. To have it ask for Brotli (`br`) too, also add the optional [`brotli`](https://hex.pm/packages/brotli) package (a NIF built with a C compiler at `mix deps.compile`):

```elixir
{:brotli, "~> 0.3.4"}
```

## Getting Started

Please follow the [installation](#installation) instructions before trying the following code.

### Initialization

This example assumes an API Key, an Application, and an Environment have been created in the ABsmartly web console.

```elixir
alias ABSmartly.SDK

{:ok, sdk} = SDK.new(
  endpoint: "https://your-company.absmartly.io/v1",
  api_key: System.get_env("ABSMARTLY_API_KEY"),
  application: "website",
  environment: "production"
)
```

#### With Optional Parameters

```elixir
{:ok, sdk} = SDK.new(
  endpoint: "https://your-company.absmartly.io/v1",
  api_key: System.get_env("ABSMARTLY_API_KEY"),
  application: "website",
  environment: "production",
  timeout: 5000,
  retries: 3,
  application_version: "1042"
)
```

**SDK Options**

| Config       | Type      | Required? | Default | Description                                                                                                                                                                   |
| :----------- | :-------- | :-------: | :-----: | :---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| endpoint     | `String`  |  &#9989;  |  `nil`  | The URL to your API endpoint. Most commonly `"https://your-company.absmartly.io/v1"`                                                                                         |
| api_key      | `String`  |  &#9989;  |  `nil`  | Your API key which can be found on the Web Console.                                                                                                                           |
| environment  | `String`  |  &#9989;  |  `nil`  | The environment of the platform where the SDK is installed. Environments are created on the Web Console and should match the available environments in your infrastructure.   |
| application  | `String`  |  &#9989;  |  `nil`  | The name of the application where the SDK is installed. Applications are created on the Web Console and should match the applications where your experiments will be running. |
| retries      | `Integer` | &#10060;  |   `5`   | Number of retry attempts for failed HTTP requests                                                                                                                             |
| timeout      | `Integer` | &#10060;  | `3000`  | Connection timeout in milliseconds                                                                                                                                            |
| application_version | `String` or `Integer` | &#10060; | `nil` | Your application's version, sent as the `X-Application-Version` header. Only a whole number of 1 to 18 digits is sent; anything else (such as `"1.2.3"`) is sent as `0`. |

## Creating a New Context

### Synchronously

```elixir
alias ABSmartly.{SDK, Context}

units = %{"session_id" => "5ebf06d8cb5d8137290c4abb64155584fbdb64d8"}

{:ok, context} = SDK.create_context(sdk, units)

true = Context.is_ready?(context)
```

### Asynchronously

```elixir
alias ABSmartly.{SDK, Context}

units = %{"session_id" => "5ebf06d8cb5d8137290c4abb64155584fbdb64d8"}

{:ok, context} = SDK.create_context_async(sdk, units)

Context.wait_until_ready(context)
```

### With Pre-fetched Data

When doing full-stack experimentation with ABsmartly, we recommend creating a context only once on the server-side. Creating a context involves a round-trip to the ABsmartly event collector. We can avoid repeating the round-trip on the client-side by sending the server-side data embedded in the first document.

```elixir
alias ABSmartly.{SDK, Context, Types}

units = %{"session_id" => "5ebf06d8cb5d8137290c4abb64155584fbdb64d8"}

context_data = %Types.ContextData{
  experiments: [...]
}

{:ok, context} = SDK.create_context_with(sdk, units, context_data)

true = Context.is_ready?(context)
```

### Refreshing the Context with Fresh Experiment Data

For long-running contexts, the context can be refreshed manually to pull updated experiment data.

```elixir
new_data = %{"experiments" => [...]}

:ok = Context.refresh(context, new_data)
```

### Setting Extra Units

You can add additional units to a context by calling the `set_unit/3` function. This may be used, for example, when a user logs in to your application, and you want to use the new unit type in the context.

**Note:** You cannot override an already set unit type as that would be a change of identity. In this case, you must create a new context instead. The `set_unit/3` and `set_units/2` functions can be called before the context is ready.

```elixir
Context.set_unit(context, "db_user_id", "1000013")

Context.set_units(context, %{
  "db_user_id" => "1000013",
  "user_type" => "premium"
})
```

## Basic Usage

### Selecting a Treatment

```elixir
variant = Context.treatment(context, "exp_test_experiment")

case variant do
  0 ->
    # User is in control group (variant 0)
    render_control_experience()
  _ ->
    # User is in treatment group
    render_treatment_experience()
end
```

### Treatment Variables

Variables allow you to change experiment parameters without code deployment.

```elixir
button_color = Context.variable_value(context, "button_color", "blue")

timeout = Context.variable_value(context, "api_timeout", 5000)
```

#### Shared variable keys

When several running experiments define the same variable key, `Context.variable_value/3` picks one winner:

- The candidates are the experiments with any variant that defines the key, tried in ascending experiment id order.
- The winner is the first candidate the unit is in: assigned, overridden or given a variant by an assignment rule. When none qualifies, the first candidate held out by a [holdout](#holdouts) supplies its control value; otherwise your default is returned.
- The value comes from the winner's variant. If that variant does not define the key, your default is returned: a later experiment is never tried because of the arm the unit got.
- Only the winner is exposed. Candidates that were checked but did not win publish no exposure of their own (a holdout covering one still publishes its exposure, as in the Java SDK, and a holdout covering the winner publishes before the winner does). `Context.peek_variable_value/3` follows the same rule and publishes nothing.

### Peek at Treatment Variants

Although generally not recommended, it is sometimes necessary to peek at a treatment without triggering an exposure. The ABsmartly SDK provides a `peek/2` function for that.

```elixir
variant = Context.peek(context, "exp_test_experiment")

if variant == 0 do
  # User is in control group
else
  # User is in treatment group
end
```

#### Peeking at Variables

```elixir
color = Context.peek_variable_value(context, "button_color", "blue")
```

### Overriding Treatment Variants

During development or testing, you may want to force a specific variant. The `set_override/3` function allows you to override the variant assignment.
The `set_override/3` and `set_overrides/2` functions can be called before the context is ready.

```elixir
Context.set_override(context, "exp_test_experiment", 1)

Context.set_overrides(context, %{
  "exp_test_experiment" => 1,
  "exp_another_test" => 0
})
```

## Advanced

### Context Attributes

Attributes are used for audience targeting. The `set_attribute/3` function can be called before the context is ready. It accepts native Elixir types directly.

```elixir
Context.set_attribute(context, "user_agent", "Mozilla/5.0")
Context.set_attribute(context, "customer_age", "new_customer")
Context.set_attribute(context, "age", 25)

Context.set_attributes(context, %{
  "user_agent" => "Mozilla/5.0",
  "customer_age" => "new_customer",
  "age" => 25
})
```

Audience filters can also use `application` and `environment`, the application and environment names configured in the SDK. They are always available, but they are not real attributes: they are not published (the collector adds them on its side) and `get_attributes/1` does not return them. Names that are not configured or empty are left out. An attribute you set with the same name, at any time, takes precedence:

```elixir
Context.set_attribute(context, "environment", "staging") # audiences now see "staging"
```

Audience filters and assignment-rule conditions can compare versions with `semver_eq`, `semver_gt`, `semver_gte`, `semver_lt` and `semver_lte`. A leading `v` and any `+build` metadata are ignored, missing parts count as `0` (`1.2` equals `1.2.0`), numeric parts compare as numbers (`1.10.0` is greater than `1.9.0`) and a pre-release sorts before its release (`1.0.0-beta` is less than `1.0.0`). A value that is missing or empty matches none of them.

```json
{"filter": [{"semver_gte": [{"var": "app_version"}, {"value": "2.4.0"}]}]}
```

### Assignment Rules

An experiment's assignment rules, set in the Web Console, are evaluated in order, and the first matching rule takes precedence over audience targeting, traffic allocation, the full-on variant and custom assignments. Only `set_override/3` wins over a rule.

- An `assign` rule gives a fixed variant.
- A `split` rule randomizes the unit over its own percentages, e.g. `20/30/50`. While the experiment's unit is missing, a split rule gives the full-on variant (0 for an experiment that is not full-on); once the unit is set, the next read randomizes it, unless that variant was already exposed.

Rule conditions see the same attributes as audience filters, including `application` and `environment`. Rules can also be scoped to environments; a rule scoped to environments never matches when the SDK has no environment configured. If the first matching rule's variant is out of range, or its split does not have one percentage per variant, normal assignment applies and later rules are not tried. Rules that are not valid are skipped.

Exposures from a rule are published with `ruleOverride: true` (and `assigned: false`) so they can be excluded from analysis. A cached assignment is re-evaluated, and exposed again, when an attribute change or a refresh changes the outcome of the rules.

### Holdouts

A holdout keeps a share of units out of a set of experiments, to measure their combined impact. Holdouts are configured in the Web Console and need no code: the SDK applies them to every experiment they cover.

- A unit **held out** of an experiment gets variant 0 (control), so `Context.treatment/2` returns 0. The experiment publishes no exposure of its own for that unit, and never wins a [shared variable key](#shared-variable-keys) over an experiment the unit is assigned to, overridden into or given by a rule: `Context.variable_value/3` falls back to the held-out experiment's control value only when no experiment defining the key is one of those, and to your default when control does not set the key. When several held-out experiments define the key, only the first one by experiment id is the fallback: if its control does not set the key, your default is returned without trying later ones.
- In a three-arm holdout, the second arm holds units out of the covered experiments that are not full-on, and full-on experiments serve their full-on variant as usual.
- An experiment covered by several holdouts is held out when any one of them holds the unit out.
- `Context.set_override/3` and a matching [assignment rule](#assignment-rules) win over a holdout.
- Each covering holdout publishes one exposure of its own (with the holdout's id and name) the first time `Context.treatment/2` or `Context.variable_value/3` reads a covered experiment, whether or not the unit is held out. `Context.peek/2` and `Context.peek_variable_value/3` publish nothing.
- Set the experiment's unit before its first exposing read. A covered experiment read without its unit has no holdout arm, so no holdout exposure is published. Setting the unit later re-resolves it only if it was not exposed yet, as in the JavaScript SDK; an exposed experiment keeps the decision the user already saw.
- A read of an experiment that is not in the context data publishes a placeholder exposure (id 0, as in the JavaScript SDK). That placeholder never counts as an exposure of the covered experiment the name later resolves to: its first real exposing read still publishes the experiment's and its holdouts' exposures, and a unit set before that read still re-resolves its holdout arms.
- The holdout arm is computed from the covered experiment's unit, once per holdout iteration, so a refresh that edits a holdout without starting a new iteration never moves a unit to another arm.

`Context.data/1` returns the holdouts in `ABSmartly.Types.ContextData`'s `holdouts` field (a list of `ABSmartly.Types.HoldoutData`), and each `ABSmartly.Types.ExperimentData` has the `holdout_ids` and `holdout_type` the collector sent.

### Switchback Experiments

A switchback experiment randomizes *clusters* over time: every unit in a cluster (for example, a store's city) sees the same variant during a period, and the variant changes on a fixed schedule. Switchbacks are configured in the Web Console and need no code; the SDK serves them as the ABsmartly collector does (the same serving rules as the Java SDK).

- The collector sends, for each linked unit type, the attribute path that holds its cluster value. Set those attributes with `Context.set_attribute/3`, for example `Context.set_attribute(context, "city", "Lisbon")`. A path can reach into maps and lists (`"profile/city"`, `"items/0/city"`).
- A cluster value is a non-empty string, or an integer, which is keyed by its decimal text (`42` and `"42"` are the same cluster). Floats (including `3.0`), booleans, maps, lists, `nil` and `""` are not cluster values.
- The first linked unit, in the order the collector sends them, whose attribute holds a value serves the experiment, and its exposure is published under that unit. When the context has no unit of a linked type, the experiment does not apply (variant 0, no exposure). When no unit has a value, two units have different values, or the value is not one of the experiment's allowed cluster values, the unit gets variant 0 and nothing is published.
- An exposure is published for each experiment and period, stamped with the time that selected the period. A later read in the period publishes again only if its assignment changed, for example because of an override, an assignment rule, an audience or a refresh.
- Set a unit's cluster attributes before the first read of the experiment in a period. Changing a cluster attribute within a period is not supported: the cluster value read first stays for the whole period, before and after its exposure is published, and the new value applies from the next period. Assignment rules and audiences are still checked again after `set_attribute/3`, so they can change the variant within the period.
- `Context.set_override/3`, an [assignment rule](#assignment-rules), a strict audience mismatch, the full-on variant and `Context.set_custom_assignment/3` apply as they do for other experiments. Before the schedule starts, the unit gets variant 0 and nothing is published (rules, a strict audience and full-on still apply).
- [Holdouts](#holdouts) never apply to a switchback experiment.
- A variable key that a switchback experiment sets follows the same rule as every shared key (see [Treatment Variables](#treatment-variables)): its experiments are read in ascending id order, the first one the unit is assigned to (or overridden into, or given by a rule) for the current period supplies the value, and only that experiment is exposed.

`ABSmartly.Types.ExperimentData` has the `randomization_type` and `switchback_*` fields the collector sent. The order of `switchback_clusters` matters, so it is a `Jason.OrderedObject`. `SDK.create_context/3`, `SDK.create_context_async/3` and `Context.refresh/1` keep that order. If you fetch context data yourself for `SDK.create_context_with/4` or `Context.refresh/2`, decode it with `ABSmartly.Switchback.Json.decode/1` instead of `Jason.decode/1`. A plain map with more than one entry has no order, so a switchback decoded that way is not served (variant 0, no exposure).

### Custom Assignments

Custom assignments allow you to implement your own assignment logic while still benefiting from ABsmartly's analytics.

```elixir
Context.set_custom_assignment(context, "exp_test_experiment", 1)

Context.set_custom_assignments(context, %{
  "exp_test_experiment" => 1,
  "exp_another_experiment" => 0
})
```

### Tracking Goals

Goals are created in the ABsmartly web console.

```elixir
Context.track(context, "signup")

Context.track(context, "purchase", %{
  "amount" => 99.99,
  "items" => 3
})
```

### Publishing Pending Data

Sometimes it is necessary to ensure all events have been published to the ABsmartly collector before proceeding. You can explicitly call the `publish/1` function.

```elixir
:ok = Context.publish(context)
```

The default publisher sends requests sequentially, targeting 9 MiB of encoded JSON and 9,000 messages after accounting for the number of units. A single event can use up to 10 MiB including shared attributes. If the collector returns HTTP 413, the publisher splits the request and tries smaller batches. After the first HTTP 413, the publisher makes at most 32 more requests without transport retries. Each individual rejection moves the event to the back of the retry queue. The publisher normally stops early after two consecutive single-event rejections. It can also retry one older event between those attempts. This retry counts towards the 32-request limit and leaves the next new event a turn.

If publishing fails, `publish/1` returns `{:error, reason}` and emits an `error` event. Only unconfirmed exposures and goals remain queued for the next `publish/1` or `finalize/1`. A timeout can leave delivery uncertain, so retrying may produce duplicates. Events that exceed the size limit on their own stay pending. Custom publishers still receive the full event map in one call.

### Finalizing

The `finalize/1` function will ensure all events have been published to the ABsmartly collector, like `publish/1`, and will also "seal" the context, preventing any further events from being tracked.

```elixir
:ok = Context.finalize(context)

true = Context.is_finalized?(context)
```

If publishing fails, `finalize/1` returns `{:error, reason}` and the context stays open with its events queued, so `finalize/1` can be called again.

`finalize/1` keeps the context process alive so it can still be inspected. For request- or session-scoped contexts, call `Context.dispose/1` instead: it finalizes (retrying a failed final publish up to `:attempts` times, default 3) and then always stops the process, releasing it and its retained state. If events could not be published it returns `{:error, {:disposed_unpublished, reason}}` so you can observe the loss; the documented integrations ignore the result because the process is released either way. Inspect the context (for example `is_finalized?/1`) before disposing, since the pid is dead afterwards.

### Custom Event Logger

The ABsmartly SDK supports custom event logging for debugging, analytics, or integrating with other systems. Event loggers can be set at the SDK level or per-context.

**Event Types**

| Event      | When                                         | Data                                 |
|------------|----------------------------------------------|--------------------------------------|
| `error`    | Context data fails to load, the `refresh/1` fetch fails or its data cannot be installed, or `publish/1` / `finalize/1` fails | Error reason                         |
| `ready`    | Context turns ready                          | ContextData used to initialize       |
| `refresh`  | `refresh/2` succeeds                         | ContextData used to refresh          |
| `publish`  | The entire publish succeeds. A partial failure emits only `error`, and the next success reports only the events still queued for that attempt. | Published events data |
| `exposure` | `treatment/2` succeeds on first exposure     | Exposure enqueued for publishing     |
| `goal`     | `track/2` or `track/3` succeeds              | Goal enqueued for publishing         |
| `close`    | `finalize/1` succeeds the first time         | `nil`                                |

## Platform-Specific Examples

### Using with Phoenix Framework

Integrate ABsmartly with Phoenix by creating a singleton GenServer and using it in your controllers.

```elixir
# lib/my_app/absmartly_service.ex
defmodule MyApp.ABSmartlyService do
  use GenServer

  alias ABSmartly.SDK

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  def get_sdk do
    GenServer.call(__MODULE__, :get_sdk)
  end

  @impl true
  def init(:ok) do
    {:ok, sdk} = SDK.new(
      endpoint: Application.get_env(:my_app, :absmartly_endpoint),
      api_key: Application.get_env(:my_app, :absmartly_api_key),
      environment: Application.get_env(:my_app, :absmartly_environment),
      application: "my_app"
    )

    {:ok, %{sdk: sdk}}
  end

  @impl true
  def handle_call(:get_sdk, _from, state) do
    {:reply, {:ok, state.sdk}, state}
  end
end

# Add to application.ex supervision tree
defmodule MyApp.Application do
  use Application

  def start(_type, _args) do
    children = [
      MyAppWeb.Endpoint,
      MyApp.ABSmartlyService
    ]

    opts = [strategy: :one_for_one, name: MyApp.Supervisor]
    Supervisor.start_link(children, opts)
  end
end

# lib/my_app_web/controllers/product_controller.ex
defmodule MyAppWeb.ProductController do
  use MyAppWeb, :controller

  alias ABSmartly.{SDK, Context}

  def show(conn, _params) do
    session_id = get_session(conn, :session_id) || generate_session_id()
    conn = put_session(conn, :session_id, session_id)

    {:ok, sdk} = MyApp.ABSmartlyService.get_sdk()

    units = %{"session_id" => session_id}

    case SDK.create_context(sdk, units) do
      {:ok, context} ->
        Context.set_attribute(context, "user_agent", get_req_header(conn, "user-agent"))

        treatment = Context.treatment(context, "exp_product_layout")

        Context.publish(context)
        Context.dispose(context)

        case treatment do
          0 -> render(conn, "show_control.html")
          _ -> render(conn, "show_treatment.html")
        end

      {:error, _reason} ->
        render(conn, "show_control.html")
    end
  end

  defp generate_session_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
```

### Using with Phoenix LiveView

Handle experiments in LiveView with proper lifecycle management.

```elixir
# lib/my_app_web/live/product_live.ex
defmodule MyAppWeb.ProductLive do
  use MyAppWeb, :live_view

  alias ABSmartly.{SDK, Context}

  def mount(_params, session, socket) do
    session_id = session["session_id"] || generate_session_id()

    {:ok, sdk} = MyApp.ABSmartlyService.get_sdk()
    units = %{"session_id" => session_id}

    case SDK.create_context(sdk, units) do
      {:ok, context} ->
        treatment = Context.treatment(context, "exp_product_layout")

        {:ok,
         socket
         |> assign(:context, context)
         |> assign(:treatment, treatment)}

      {:error, _reason} ->
        {:ok,
         socket
         |> assign(:context, nil)
         |> assign(:treatment, 0)}
    end
  end

  def handle_event("purchase", %{"amount" => amount}, socket) do
    if context = socket.assigns.context do
      Context.track(context, "purchase", %{"amount" => String.to_float(amount)})
      Context.publish(context)
    end

    {:noreply, socket}
  end

  def terminate(_reason, socket) do
    if context = socket.assigns.context do
      Context.dispose(context)
    end

    :ok
  end

  def render(assigns) do
    ~H"""
    <%= if @treatment == 0 do %>
      <div class="control-group">Control Layout</div>
    <% else %>
      <div class="treatment-group">Treatment Layout</div>
    <% end %>
    """
  end

  defp generate_session_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end
```

### Using with Plug

Create a Plug to automatically manage ABsmartly contexts for requests.

```elixir
# lib/my_app_web/plugs/absmartly_context.ex
defmodule MyAppWeb.Plugs.ABSmartlyContext do
  import Plug.Conn

  alias ABSmartly.{SDK, Context}

  def init(opts), do: opts

  def call(conn, _opts) do
    session_id = get_session(conn, :session_id) || generate_session_id()
    conn = put_session(conn, :session_id, session_id)

    {:ok, sdk} = MyApp.ABSmartlyService.get_sdk()
    units = %{"session_id" => session_id}

    case SDK.create_context(sdk, units) do
      {:ok, context} ->
        user_agent =
          case get_req_header(conn, "user-agent") do
            [ua | _] -> ua
            [] -> "unknown"
          end

        Context.set_attribute(context, "user_agent", user_agent)

        conn
        |> assign(:absmartly_context, context)
        |> register_before_send(&finalize_context/1)

      {:error, _reason} ->
        conn
    end
  end

  defp finalize_context(conn) do
    if context = conn.assigns[:absmartly_context] do
      Context.publish(context)
      Context.dispose(context)
    end

    conn
  end

  defp generate_session_id do
    :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
  end
end

# Use in router
# lib/my_app_web/router.ex
defmodule MyAppWeb.Router do
  use MyAppWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_flash
    plug :protect_from_forgery
    plug :put_secure_browser_headers
    plug MyAppWeb.Plugs.ABSmartlyContext
  end

  scope "/", MyAppWeb do
    pipe_through :browser

    get "/", PageController, :index
  end
end
```

## Changelog

### Compressed context fetches

#### Changed

- **The context fetch asks for a compressed response.** The context GET (on creation and refresh) sends `Accept-Encoding: gzip`, or `br, gzip` when the optional `brotli` package is installed, and decodes the response by its `Content-Encoding`. A response without `Content-Encoding` is used as before.

### Switchback experiments are served

#### Added

- **Switchback experiments** (see [Switchback Experiments](#switchback-experiments)), served by the collector's cluster rules exactly as in the Java SDK: the cluster value is read from the context attributes at each linked unit type's path, the variant follows the experiment's balanced schedule for the period, and one exposure is published per period under the serving unit. The cluster value is read once per period; changing a cluster attribute within a period is not supported, and the new value applies from the next period. Holdouts never apply to a switchback.
- `ABSmartly.Types.ExperimentData` has new fields, all defaulting to `nil`: `randomization_type` (the `randomizationType` the collector sent), `switchback_clusters`, `switchback_cluster_values`, `switchback_start_at`, `switchback_period_ms`, `switchback_carryover_duration_ms`, `switchback_burn_in_duration_ms`, `switchback_burn_out_duration_ms`, `switchback_design_type` and `switchback_estimand` (read only for a switchback experiment). Payloads without switchbacks are handled exactly as before.
- `ABSmartly.Switchback.Json.decode/1` decodes context JSON with each `switchbackClusters` kept in order, for context data you fetch yourself. `normalize/1` converts already ordered decoded context data to maps while preserving those cluster objects.

#### Changed

- **Switchback experiments change assignment.** Earlier versions served a switchback experiment like a unit experiment (a sticky variant for its `unitType`), so their exposures did not follow the schedule, and a payload with a switchback that has no `unitType` failed the whole context (`Missing required experiment fields`), so every experiment served control. Units in running switchback experiments now move to the scheduled variant of their cluster, change variant at each period, and get one exposure per period; units without a cluster value get variant 0 and no exposure. Unit experiments are unchanged.
- Only an integer attribute is a numeric cluster value: `3` is the cluster `"3"`, while `3.0`, like every float, is not a cluster value. JSON payloads keep that difference, since Jason decodes `3.0` as a float.

### Shared variable keys pick one winner

#### Fixed

- Shared variable keys: when two or more running experiments define the same variable key, `Context.variable_value/3` exposed every experiment it checked for the key, including ones the unit was not in (audience mismatch, no unit for the experiment's unit type) and ones that did not end up supplying the value, recording users in experiments they never saw. When the winning experiment's variant did not define the key, the value fell through to a later experiment, so the wrong experiment could win, and candidates were tried in context-data order rather than by experiment id. Anyone with two or more running experiments sharing a variable key is affected. The rule now applied, matching the Java SDK: the candidates are the experiments with any variant that defines the key, by ascending experiment id; the winner is the first one the unit is assigned to, overridden into or given a variant by an assignment rule (else the first held-out one, for its control value; else the default); the winner's variant supplies the value, or the default when it lacks the key; and only the winner is exposed. `Context.peek_variable_value/3` exposes nothing.

#### Changed

- `Context.variable_keys/1` lists each key's experiments by ascending experiment id (as in the Java SDK) instead of in context-data order, and an experiment repeating an id already listed for the key is left out. Ids are compared as the Java SDK reads them: a float id by its integer part (`5.0` and `5.7` are 5) and a string of ASCII digits, ignoring surrounding whitespace, as its integer (`" 5"` is 5, `""` is 0).
- With shared variable keys, a winner whose variant lacks the key now returns the default instead of a later experiment's value, and experiments that were checked but did not win are no longer exposed (see Fixed above).
- On an exposing variable read, the exposures of the holdouts covering the winning experiment are queued before the winner's own exposure, as in the Java SDK.
- A variable read no longer exposes an experiment the unit is not in, even when it is the only experiment defining the key: an experiment whose unit is missing, or that excludes the unit by a strict audience, returns the default with no exposure.
- An experiment passed over on a variable read because its unit was missing, and not exposed, is assigned again once that unit is set (`set_unit/3`, `set_units/2`), so a later read after login gets its real variant rather than a provisional control.

### Holdouts are applied

#### Added

- `ABSmartly.Types.ContextData` has a new `holdouts` field (default `[]`), `ABSmartly.Types.ExperimentData` has new `holdout_ids` and `holdout_type` fields (default `nil`), and there is a new `ABSmartly.Types.HoldoutData` struct. Payloads without holdouts are handled exactly as before.

#### Changed

- **Holdouts** (see [Holdouts](#holdouts)), as in the JavaScript SDK: experiments covered by a holdout through `holdoutIds` are held out (variant 0, no exposure of their own) for units in the holdout's held-out arm, unless an override or matching assignment rule takes precedence; each covering holdout publishes its own exposure if the experiment's unit is set before its first exposing read. Two-arm and three-arm holdouts are supported; the number of arms comes from the holdout's `split`.

### Assignment rules, semver operators and a versioned `X-Agent`

#### Added

- **Assignment rules.** `assign` and `split` rules from an experiment's `assignmentRules` are applied (see [Assignment Rules](#assignment-rules)). An `assignmentRules` value that is not a JSON string, or not valid JSON, is ignored for that experiment only.
- **Semver operators.** `semver_eq`, `semver_gt`, `semver_gte`, `semver_lt` and `semver_lte` for audience filters and rule conditions.
- **`ABSmartly.HTTP.Client.agent/0`** returns the `X-Agent` header value.

#### Changed

- **Exposures carry `ruleOverride`.** `ABSmartly.Types.Exposure` (the `:exposure` event's data) has a new `rule_override` field, and every published exposure now has a `ruleOverride` key: `true` when a rule chose the variant, `false` for every other exposure (always sent, as in the JavaScript SDK).
- **`X-Agent` is versioned.** The `X-Agent` header value sent on every request is now `absmartly-elixir-sdk/<version>` (e.g. `absmartly-elixir-sdk/1.0.0`) instead of `absmartly-elixir-sdk`, so the collector can report which SDK version sent each request.

### Audiences always see `application` and `environment`

**Before:** audience filters saw only the attributes you set. The Web Console offers `application` and `environment` as attributes because the collector adds them to every event, but the SDK never had them, so a condition on either evaluated against a missing value and never matched.

**After:** the SDK always evaluates audiences with `application` and `environment` set to the names configured in the SDK. An attribute you set with the same name, at any time, overrides them. Names that are not configured or empty are left out. They are not published (the collector adds them server-side) and `get_attributes/1` does not return them. The SDK never injects `app_version` (one you set yourself with `Context.set_attribute(context, "app_version", ...)` is still used and published like any other attribute).

**This changes assignment for running experiments.** A unit in an experiment with Audience enforced (`audienceStrict`) and an `environment` or `application` condition currently gets variant 0, even when it matches the condition and even when the experiment is full-on. After upgrading, a matching unit is randomised normally (or gets the full-on variant). Those experiments are broken today; this release fixes them, but their exposures will change. This SDK has never injected `app_version`, so audiences can only use an `app_version` value you set yourself (unchanged by this release).

## About A/B Smartly

**A/B Smartly** is the leading provider of state-of-the-art, on-premises, full-stack experimentation platforms for engineering and product teams that want to confidently deploy features as fast as they can develop them.

A/B Smartly's real-time analytics helps engineering and product teams ensure that new features will improve the customer experience without breaking or degrading performance and/or business metrics.

### Have a look at our growing list of clients and SDKs:

- [JavaScript SDK](https://www.github.com/absmartly/javascript-sdk)
- [Java SDK](https://www.github.com/absmartly/java-sdk)
- [PHP SDK](https://www.github.com/absmartly/php-sdk)
- [Swift SDK](https://www.github.com/absmartly/swift-sdk)
- [Vue2 SDK](https://www.github.com/absmartly/vue2-sdk)
- [Vue3 SDK](https://www.github.com/absmartly/vue3-sdk)
- [React SDK](https://www.github.com/absmartly/react-sdk)
- [Python3 SDK](https://www.github.com/absmartly/python3-sdk)
- [Go SDK](https://www.github.com/absmartly/go-sdk)
- [Ruby SDK](https://www.github.com/absmartly/ruby-sdk)
- [.NET SDK](https://www.github.com/absmartly/dotnet-sdk)
- [Dart SDK](https://www.github.com/absmartly/dart-sdk)
- [Flutter SDK](https://www.github.com/absmartly/flutter-sdk)
- [Elixir SDK](https://www.github.com/absmartly/elixir-sdk) (this package)
