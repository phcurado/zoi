if Code.ensure_loaded?(Phoenix.HTML) do
  defimpl Phoenix.HTML.FormData, for: Zoi.Context do
    @impl true
    def to_form(%Zoi.Context{} = context, opts) do
      %{input: input, parsed: parsed} = context

      params = input || %{}

      {name, context, opts} = name_params_and_opts(context, opts)
      {action, opts} = Keyword.pop(opts, :action, nil)
      id = Keyword.get(opts, :id) || name

      unless is_binary(id) or is_nil(id) do
        raise ArgumentError, ":id option in form_for must be a binary/string, got: #{inspect(id)}"
      end

      %Phoenix.HTML.Form{
        source: context,
        impl: __MODULE__,
        id: id,
        action: action,
        name: name,
        errors: form_for_errors(context, action),
        data: parsed || input || %{},
        params: params,
        options: opts
      }
    end

    defp name_params_and_opts(context, opts) do
      case Keyword.pop(opts, :as) do
        {nil, opts} -> {nil, context, opts}
        {name, opts} -> {to_string(name), context, opts}
      end
    end

    @impl true
    def to_form(
          %Zoi.Context{},
          %Phoenix.HTML.Form{source: %Zoi.Context{} = context} = parent,
          field,
          opts
        ) do
      {default, opts} = Keyword.pop(opts, :default, %{})
      {name_override, opts} = Keyword.pop(opts, :as)
      {action, opts} = Keyword.pop(opts, :action, parent.action)

      field_str = to_string(field)

      name =
        cond do
          is_binary(name_override) -> name_override
          parent.name -> "#{parent.name}[#{field_str}]"
          true -> field_str
        end

      id = Keyword.get(opts, :id) || name

      {data, params} =
        scope_nested(parent.data, parent.params, field, field_str, default)

      nested_schema = field_schema(context.schema, field)

      # Use schema to determine if this is an array field, not the data
      case find_array_schema(nested_schema) do
        %Zoi.Types.Array{inner: inner_schema} ->
          items_data = to_indexed_map(data)
          items_params = to_indexed_map(params)
          items_parsed = to_indexed_map(extract_field(context.parsed, field, field_str))
          items_input = to_indexed_map(extract_field(context.input, field_str, field))

          indices =
            (Map.keys(items_data) ++ Map.keys(items_params))
            |> Enum.uniq()
            |> Enum.sort()

          Enum.map(indices, fn idx ->
            item_errors = scope_collection_errors(context.errors, field, field_str, idx)

            item_context = %Zoi.Context{
              schema: inner_schema,
              input: Map.get(items_input, idx),
              parsed: Map.get(items_parsed, idx),
              errors: item_errors,
              valid?: item_errors == []
            }

            %Phoenix.HTML.Form{
              source: item_context,
              impl: __MODULE__,
              index: idx,
              id: "#{id}[#{idx}]",
              name: "#{name}[#{idx}]",
              data: Map.get(items_data, idx, %{}),
              params: Map.get(items_params, idx, %{}),
              action: action,
              errors: direct_errors(item_errors),
              options: opts
            }
          end)

        nil ->
          nested_errors = scope_object_errors(context.errors, field, field_str)

          nested_context = %Zoi.Context{
            schema: nested_schema,
            input: extract_field(context.input, field_str, field),
            parsed: extract_field(context.parsed, field, field_str),
            errors: nested_errors,
            valid?: nested_errors == []
          }

          [
            %Phoenix.HTML.Form{
              source: nested_context,
              impl: __MODULE__,
              id: id,
              name: name,
              data: ensure_map(data, default),
              params: ensure_map(params, %{}),
              action: action,
              errors: direct_errors(nested_errors),
              options: opts
            }
          ]
      end
    end

    # Extract nested data and params for a specific field
    # Tries both atom and string keys for maximum compatibility
    defp scope_nested(data, params, field_atom, field_string, default) do
      if is_map(data) and is_map(params) do
        data_value = extract_field(data, field_atom, field_string, default)
        params_value = extract_field(params, field_string, field_atom, %{})
        {data_value, params_value}
      else
        {data || default, params || %{}}
      end
    end

    defp extract_field(map, primary_key, fallback_key, default \\ nil)

    defp extract_field(map, primary_key, fallback_key, default) when is_map(map) do
      value =
        case Map.fetch(map, primary_key) do
          {:ok, val} when not is_nil(val) -> val
          _ -> Map.get(map, fallback_key)
        end

      if is_nil(value), do: default, else: value
    end

    defp extract_field(_other, _primary_key, _fallback_key, default), do: default

    defp to_indexed_map(list) when is_list(list) do
      list
      |> Enum.with_index()
      |> Map.new(fn {value, index} -> {index, value} end)
    end

    defp to_indexed_map(%_{} = struct), do: %{0 => struct}
    defp to_indexed_map(%{} = map) when map_size(map) == 0, do: %{}

    defp to_indexed_map(%{} = map) do
      if Enum.all?(map, fn {key, _} -> is_integer(key) end) do
        map
      else
        %{0 => map}
      end
    end

    defp to_indexed_map(_), do: %{}

    defp ensure_map(%{} = m, _fallback), do: m

    defp ensure_map(m, fallback) do
      if is_list(m) and Keyword.keyword?(m) do
        Map.new(m)
      else
        fallback
      end
    end

    defp scope_object_errors(errors, field, field_str) do
      Enum.flat_map(errors, fn
        %Zoi.Error{path: [key | rest]} = error when key == field or key == field_str ->
          [%{error | path: rest}]

        _ ->
          []
      end)
    end

    defp scope_collection_errors(errors, field, field_str, idx) do
      Enum.flat_map(errors, fn
        %Zoi.Error{path: [key, ^idx | rest]} = error when key == field or key == field_str ->
          [%{error | path: rest}]

        _ ->
          []
      end)
    end

    @impl true
    def input_validations(_context, _form, _field), do: []

    @impl true
    def input_value(%{parsed: parsed, input: data}, %{params: params, data: form_data}, field)
        when is_atom(field) or is_binary(field) do
      key = to_string(field)

      with :error <- fetch_key(params, [key]),
           :error <- fetch_key(parsed, [field, key]),
           :error <- fetch_key(data, [field, key]),
           :error <- fetch_key(form_data, [field, key]) do
        nil
      else
        {:ok, value} -> value
      end
    end

    defp fetch_key(map, keys) when is_map(map) do
      Enum.find_value(keys, :error, fn key ->
        case Map.fetch(map, key) do
          {:ok, _} = found -> found
          :error -> nil
        end
      end)
    end

    defp fetch_key(_other, _keys), do: :error

    defp form_for_errors(_context, :ignore), do: []

    defp form_for_errors(%Zoi.Context{errors: errors}, _action) do
      direct_errors(errors)
    end

    defp direct_errors(errors) do
      Enum.flat_map(errors, fn
        %Zoi.Error{path: [], issue: issue} ->
          [base: issue]

        %Zoi.Error{path: [field], issue: issue} when is_atom(field) or is_binary(field) ->
          [{field, issue}]

        _ ->
          []
      end)
    end

    defp find_array_schema(%Zoi.Types.Array{} = array), do: array

    defp find_array_schema(%Zoi.Types.Union{schemas: schemas}) do
      Enum.find_value(schemas, &find_array_schema/1)
    end

    defp find_array_schema(_schema), do: nil

    defp field_schema(%Zoi.Types.Map{fields: fields}, field)
         when is_list(fields) and (is_atom(field) or is_binary(field)) do
      find_field_schema(fields, field)
    end

    defp field_schema(%Zoi.Types.Struct{fields: fields}, field)
         when is_list(fields) and (is_atom(field) or is_binary(field)) do
      find_field_schema(fields, field)
    end

    defp field_schema(%Zoi.Types.Union{schemas: schemas}, field) do
      Enum.find_value(schemas, &field_schema(&1, field))
    end

    defp field_schema(_schema, _field), do: nil

    defp find_field_schema(fields, field) do
      field_str = to_string(field)

      case List.keyfind(fields, field, 0) ||
             Enum.find(fields, fn {key, _schema} -> to_string(key) == field_str end) do
        {_key, schema} -> schema
        nil -> nil
      end
    end
  end
end
