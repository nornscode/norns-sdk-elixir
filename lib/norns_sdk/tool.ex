defmodule NornsSdk.Tool do
  @moduledoc """
  Defines a tool that an agent can call.

  ## Usage

      defmodule MyTools.SearchDocs do
        use NornsSdk.Tool,
          name: "search_docs",
          description: "Search product documentation",
          side_effect: false

        @impl true
        def input_schema do
          %{
            "type" => "object",
            "properties" => %{
              "query" => %{"type" => "string", "description" => "Search query"}
            },
            "required" => ["query"]
          }
        end

        @impl true
        def execute(%{"query" => query}) do
          results = MyApp.Docs.search(query)
          {:ok, results}
        end
      end

  Options: `:name`, `:description`, `:side_effect` and `:pack` (a short
  lowercase name grouping related tools, which an agent can be offered whole
  with `packs:`).

  While `execute/1` runs, `NornsSdk.current_run_id/0`,
  `NornsSdk.current_caller/0` and `NornsSdk.acting_for/0` describe the call.
  """

  @callback input_schema() :: map()
  @callback execute(input :: map()) :: {:ok, String.t()} | {:error, String.t()}

  defmacro __using__(opts) do
    name = Keyword.fetch!(opts, :name)
    description = Keyword.fetch!(opts, :description)
    side_effect = Keyword.get(opts, :side_effect, false)
    # A short lowercase name grouping it with related tools ("coding"). An
    # agent can be offered a whole pack with `packs: [...]`.
    pack = Keyword.get(opts, :pack)

    if pack != nil and not Regex.match?(~r/\A[a-z0-9][a-z0-9_.-]{0,62}\z/, pack) do
      raise ArgumentError,
            "Tool '#{name}': pack must be lowercase letters, digits, '_', '.' or '-', got #{inspect(pack)}"
    end

    quote do
      @behaviour NornsSdk.Tool

      def __tool_name__, do: unquote(name)
      def __tool_description__, do: unquote(description)
      def __tool_side_effect__, do: unquote(side_effect)
      def __tool_pack__, do: unquote(pack)

      def to_registration do
        Map.merge(
          %{
            "name" => __tool_name__(),
            "description" => __tool_description__(),
            "input_schema" => input_schema(),
            "side_effect" => __tool_side_effect__()
          },
          unquote(if pack, do: Macro.escape(%{"pack" => pack}), else: Macro.escape(%{}))
        )
      end
    end
  end
end
