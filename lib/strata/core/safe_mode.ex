defmodule Strata.Core.SafeMode do
  @moduledoc """
  Connection-level query and mutation safety guardrails (`:unrestricted`, `:confirm_writes`, `:read_only`).
  Shared across TUI execution, DataGrid staged commits, AI SQL generation, and MCP tools.
  """

  alias Strata.ConnectionProfile

  @type safety_mode :: :unrestricted | :confirm_writes | :read_only

  @read_only_prefixes ~w(SELECT WITH SHOW DESCRIBE DESC EXPLAIN PRAGMA VALUES TABLE)
  @destructive_ddl_re ~r/\b(DROP|TRUNCATE|ALTER|RENAME)\b/i
  @write_verb_re ~r/^\s*(INSERT|UPDATE|DELETE|REPLACE|MERGE|UPSERT|CREATE|DROP|ALTER|TRUNCATE|GRANT|REVOKE|COPY|VACUUM|REINDEX|ATTACH|DETACH|DO|CALL)\b/i

  @doc """
  Normalizes and returns the safety mode configured on `profile` (default `:unrestricted`).
  """
  @spec mode(ConnectionProfile.t() | map() | nil) :: safety_mode()
  def mode(nil), do: :unrestricted

  def mode(%{options: opts}) when is_map(opts) do
    raw = Map.get(opts, :safety_mode) || Map.get(opts, "safety_mode")
    normalize_mode(raw)
  end

  def mode(_), do: :unrestricted

  @doc """
  Normalizes a string or atom safety mode value.
  """
  @spec normalize_mode(term()) :: safety_mode()
  def normalize_mode(val) when val in [:unrestricted, :confirm_writes, :read_only], do: val
  def normalize_mode("read_only"), do: :read_only
  def normalize_mode("confirm_writes"), do: :confirm_writes
  def normalize_mode("unrestricted"), do: :unrestricted
  def normalize_mode(_), do: :unrestricted

  @doc """
  Returns human-readable label for a safety mode.
  """
  @spec label(safety_mode()) :: String.t()
  def label(:read_only), do: "Read-Only"
  def label(:confirm_writes), do: "Confirm Writes"
  def label(:unrestricted), do: "Unrestricted"

  @doc """
  Cycles safety mode (`:unrestricted` -> `:confirm_writes` -> `:read_only` -> `:unrestricted`).
  """
  @spec next_mode(safety_mode()) :: safety_mode()
  def next_mode(:unrestricted), do: :confirm_writes
  def next_mode(:confirm_writes), do: :read_only
  def next_mode(:read_only), do: :unrestricted

  @doc """
  Classifies whether `sql` is read-only, a destructive statement, or missing a `WHERE` clause.
  """
  @spec classify_sql(String.t()) :: %{
          read_only?: boolean(),
          destructive?: boolean(),
          missing_where?: boolean(),
          reason: String.t() | nil
        }
  def classify_sql(sql) when is_binary(sql) do
    statements = scan_statements(sql)

    Enum.reduce(
      statements,
      %{read_only?: true, destructive?: false, missing_where?: false, reason: nil},
      fn stmt, acc ->
        first_word =
          stmt
          |> String.trim_leading()
          |> String.split(~r/\s+/, parts: 2)
          |> List.first()
          |> to_string()
          |> String.upcase()

        stmt_read_only? =
          first_word in @read_only_prefixes and not Regex.match?(@write_verb_re, stmt) and
            not has_cte_write?(stmt)

        ddl_destructive? = Regex.match?(@destructive_ddl_re, stmt)

        missing_where? =
          Regex.match?(~r/^\s*(DELETE|UPDATE)\b/i, stmt) and
            not Regex.match?(~r/\bWHERE\b/i, stmt)

        reason =
          cond do
            acc.reason != nil -> acc.reason
            ddl_destructive? -> "Destructive DDL statement (#{first_word})"
            missing_where? -> "#{first_word} without WHERE clause"
            not stmt_read_only? -> "Write statement (#{first_word})"
            true -> nil
          end

        %{
          read_only?: acc.read_only? and stmt_read_only?,
          destructive?: acc.destructive? or ddl_destructive? or missing_where?,
          missing_where?: acc.missing_where? or missing_where?,
          reason: reason
        }
      end
    )
  end

  def classify_sql(_),
    do: %{read_only?: false, destructive?: false, missing_where?: false, reason: "Invalid SQL"}

  @doc """
  Checks whether `sql` is allowed on `profile`.
  Returns `:ok`, `{:confirm, reason}`, or `{:error, {:safe_mode_blocked, reason}}`.
  Pass `force_read_only: true` (e.g., for headless MCP) to enforce read-only regardless of profile setting.
  """
  @spec check_sql(ConnectionProfile.t() | map() | nil, String.t(), keyword()) ::
          :ok | {:confirm, String.t()} | {:error, {:safe_mode_blocked, String.t()}}
  def check_sql(profile, sql, opts \\ []) when is_binary(sql) do
    effective_mode =
      if Keyword.get(opts, :force_read_only, false) do
        :read_only
      else
        mode(profile)
      end

    confirmed? = Keyword.get(opts, :confirmed, false)
    info = classify_sql(sql)

    cond do
      effective_mode == :read_only and not info.read_only? ->
        {:error,
         {:safe_mode_blocked, "Read-Only Safe Mode blocked #{info.reason || "non-read-only SQL"}"}}

      confirmed? ->
        :ok

      info.destructive? ->
        {:confirm, info.reason || "Potentially destructive SQL"}

      effective_mode == :confirm_writes and not info.read_only? ->
        {:confirm, info.reason || "Write operation requires confirmation"}

      true ->
        :ok
    end
  end

  @doc """
  Checks whether staged DataGrid table mutations are allowed for `profile`.
  """
  @spec check_mutation(ConnectionProfile.t() | map() | nil, keyword()) ::
          :ok | {:confirm, String.t()} | {:error, {:safe_mode_blocked, String.t()}}
  def check_mutation(profile, opts \\ []) do
    confirmed? = Keyword.get(opts, :confirmed, false)

    case mode(profile) do
      :read_only ->
        {:error, {:safe_mode_blocked, "Connection is in Read-Only Safe Mode"}}

      :confirm_writes when not confirmed? ->
        {:confirm, "Connection Safe Mode requires confirmation before committing changes"}

      _ ->
        :ok
    end
  end

  defp has_cte_write?(stmt) do
    Regex.match?(~r/^\s*WITH\b/i, stmt) and
      Regex.match?(~r/\b(INSERT\s+INTO|UPDATE\s+\w+\s+SET|DELETE\s+FROM|MERGE\s+INTO)\b/i, stmt)
  end

  @doc false
  @spec scan_statements(String.t()) :: [String.t()]
  def scan_statements(sql) when is_binary(sql) do
    do_scan(sql, [], [], :top)
  end

  defp do_scan("", cur, acc, :top) do
    final = finalize_stmt(cur)
    list = if final == "", do: acc, else: [final | acc]
    Enum.reverse(list)
  end

  # Line comment (-- ... \n)
  defp do_scan(<<"--", rest::binary>>, cur, acc, :top) do
    do_scan(skip_to_newline(rest), [?\s | cur], acc, :top)
  end

  # Block comment (/* ... */) with nesting support
  defp do_scan(<<"/*", rest::binary>>, cur, acc, :top) do
    do_scan(skip_block_comment(rest, 1), [?\s | cur], acc, :top)
  end

  # Single-quoted string literal ('...' with '' or \' escapes)
  defp do_scan(<<?', rest::binary>>, cur, acc, :top) do
    do_scan(skip_single_quote(rest), ["''" | cur], acc, :top)
  end

  # Double-quoted identifier ("..." with "" or \" escapes)
  defp do_scan(<<?", rest::binary>>, cur, acc, :top) do
    do_scan(skip_double_quote(rest), ["_id_" | cur], acc, :top)
  end

  # PostgreSQL dollar-quoted string/block ($$...$$ or $tag$...$tag$)
  defp do_scan(<<?$, rest::binary>> = sql, cur, acc, :top) do
    case parse_dollar_tag(rest, []) do
      {:ok, tag, after_open} ->
        do_scan(skip_dollar_quote(after_open, tag), [" ''" | cur], acc, :top)

      :error ->
        <<?$, after_dollar::binary>> = sql
        do_scan(after_dollar, [?$ | cur], acc, :top)
    end
  end

  # Top-level statement delimiter
  defp do_scan(<<?;, rest::binary>>, cur, acc, :top) do
    stmt = finalize_stmt(cur)
    next_acc = if stmt == "", do: acc, else: [stmt | acc]
    do_scan(rest, [], next_acc, :top)
  end

  defp do_scan(<<ch::utf8, rest::binary>>, cur, acc, :top) do
    do_scan(rest, [<<ch::utf8>> | cur], acc, :top)
  end

  defp do_scan(<<byte, rest::binary>>, cur, acc, :top) do
    do_scan(rest, [byte | cur], acc, :top)
  end

  defp skip_to_newline(""), do: ""
  defp skip_to_newline(<<?\n, rest::binary>>), do: rest
  defp skip_to_newline(<<_, rest::binary>>), do: skip_to_newline(rest)

  defp skip_block_comment("", _depth), do: ""
  defp skip_block_comment(<<"/*", rest::binary>>, depth), do: skip_block_comment(rest, depth + 1)
  defp skip_block_comment(<<"*/", rest::binary>>, 1), do: rest
  defp skip_block_comment(<<"*/", rest::binary>>, depth), do: skip_block_comment(rest, depth - 1)
  defp skip_block_comment(<<_, rest::binary>>, depth), do: skip_block_comment(rest, depth)

  defp skip_single_quote(""), do: ""
  defp skip_single_quote(<<"''", rest::binary>>), do: skip_single_quote(rest)
  defp skip_single_quote(<<"\\'", rest::binary>>), do: skip_single_quote(rest)
  defp skip_single_quote(<<"\\\\", rest::binary>>), do: skip_single_quote(rest)
  defp skip_single_quote(<<?', rest::binary>>), do: rest
  defp skip_single_quote(<<_, rest::binary>>), do: skip_single_quote(rest)

  defp skip_double_quote(""), do: ""
  defp skip_double_quote(<<"\"\"", rest::binary>>), do: skip_double_quote(rest)
  defp skip_double_quote(<<"\\\"", rest::binary>>), do: skip_double_quote(rest)
  defp skip_double_quote(<<?", rest::binary>>), do: rest
  defp skip_double_quote(<<_, rest::binary>>), do: skip_double_quote(rest)

  defp parse_dollar_tag(<<?$, rest::binary>>, acc) do
    tag = "$" <> (acc |> Enum.reverse() |> IO.iodata_to_binary()) <> "$"
    {:ok, tag, rest}
  end

  defp parse_dollar_tag(<<c, rest::binary>>, acc)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?_ do
    if acc == [] and c in ?0..?9 do
      :error
    else
      parse_dollar_tag(rest, [c | acc])
    end
  end

  defp parse_dollar_tag(_other, _acc), do: :error

  defp skip_dollar_quote("", _tag), do: ""

  defp skip_dollar_quote(bin, tag) do
    tag_len = byte_size(tag)

    if byte_size(bin) >= tag_len and binary_part(bin, 0, tag_len) == tag do
      binary_part(bin, tag_len, byte_size(bin) - tag_len)
    else
      <<_, rest::binary>> = bin
      skip_dollar_quote(rest, tag)
    end
  end

  defp finalize_stmt(cur) do
    cur |> Enum.reverse() |> IO.iodata_to_binary() |> String.trim()
  end
end
