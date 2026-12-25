defmodule Strata.UI.Components.SQLEditor.Document do
  @moduledoc """
  Pure SQL document primitives: syntax tokenizer, multi-line cursor editing,
  gutter metrics, soft-wrapping visual layout, and viewport scroll bounds.
  """

  @keywords MapSet.new(~w(
    SELECT FROM WHERE INSERT INTO UPDATE DELETE JOIN INNER LEFT RIGHT OUTER CROSS FULL
    ON GROUP BY ORDER HAVING LIMIT OFFSET AS AND OR NOT IN IS NULL LIKE ILIKE CREATE
    TABLE DROP ALTER INDEX PRIMARY KEY FOREIGN REFERENCES DEFAULT VALUES SET WITH
    UNION ALL CASE WHEN THEN ELSE END ASC DESC COUNT SUM AVG MIN MAX DISTINCT TRUE FALSE
    BOOLEAN INTEGER VARCHAR TEXT TIMESTAMP DATE
  ))

  @multiline_comment_re ~r|\A/\*.*?\*/|s
  @single_quote_re ~r/\A'(?:[^'\\]|\\.)*'/
  @double_quote_re ~r/\A"(?:[^"\\]|\\.)*"/
  @ws_re ~r/^\s+/

  @type cursor :: {non_neg_integer(), non_neg_integer()}
  @type token :: %{type: atom(), text: String.t()}

  @doc """
  Tokenizes a SQL string into syntax-highlighted tokens.
  """
  @spec tokenize(String.t()) :: [token()]
  def tokenize(sql) when is_binary(sql) do
    do_tokenize(sql, [])
  end

  defp do_tokenize("", acc), do: Enum.reverse(acc)

  # Comments (-- ... and /* ... */)
  defp do_tokenize(<<"--", _::binary>> = sql, acc) do
    {comment, rest} = split_at_newline(sql)
    do_tokenize(rest, [%{type: :comment, text: comment} | acc])
  end

  defp do_tokenize(<<"/*", _::binary>> = sql, acc) do
    case Regex.run(@multiline_comment_re, sql) do
      [matched] ->
        do_tokenize(rest_after_match(sql, matched), [%{type: :comment, text: matched} | acc])

      nil ->
        do_tokenize("", [%{type: :comment, text: sql} | acc])
    end
  end

  # Strings ('...' or "...")
  defp do_tokenize(<<?', _::binary>> = sql, acc) do
    case Regex.run(@single_quote_re, sql) do
      [matched] ->
        do_tokenize(rest_after_match(sql, matched), [%{type: :string, text: matched} | acc])

      nil ->
        {str, rest} = split_at_newline(sql)
        do_tokenize(rest, [%{type: :string, text: str} | acc])
    end
  end

  defp do_tokenize(<<?", _::binary>> = sql, acc) do
    case Regex.run(@double_quote_re, sql) do
      [matched] ->
        do_tokenize(rest_after_match(sql, matched), [%{type: :string, text: matched} | acc])

      nil ->
        {str, rest} = split_at_newline(sql)
        do_tokenize(rest, [%{type: :string, text: str} | acc])
    end
  end

  # Two-char operators
  defp do_tokenize(<<op::binary-size(2), rest::binary>>, acc)
       when op in ["<=", ">=", "<>", "!="] do
    do_tokenize(rest, [%{type: :operator, text: op} | acc])
  end

  # Single-char operators
  defp do_tokenize(<<c, rest::binary>>, acc) when c in [?=, ?<, ?>, ?+, ?-, ?*, ?/] do
    do_tokenize(rest, [%{type: :operator, text: <<c>>} | acc])
  end

  # Punctuation
  defp do_tokenize(<<c, rest::binary>>, acc) when c in [?,, ?(, ?), ?;] do
    do_tokenize(rest, [%{type: :punctuation, text: <<c>>} | acc])
  end

  # ASCII whitespace span
  defp do_tokenize(<<c, _::binary>> = sql, acc) when c in [?\s, ?\t, ?\n, ?\r] do
    {ws, rest} = split_span(sql, :ws)
    do_tokenize(rest, [%{type: :whitespace, text: ws} | acc])
  end

  # Numbers (\d+(\.\d+)?)
  defp do_tokenize(<<c, _::binary>> = sql, acc) when c in ?0..?9 do
    {num, rest} = split_number(sql)
    do_tokenize(rest, [%{type: :number, text: num} | acc])
  end

  # Identifiers / Keywords ([a-zA-Z_][a-zA-Z0-9_]*)
  defp do_tokenize(<<c, _::binary>> = sql, acc)
       when c in ?a..?z or c in ?A..?Z or c == ?_ do
    {word, rest} = split_span(sql, :ident)
    type = if MapSet.member?(@keywords, String.upcase(word)), do: :keyword, else: :identifier
    do_tokenize(rest, [%{type: type, text: word} | acc])
  end

  # Fallback for non-ASCII whitespace or unknown characters
  defp do_tokenize(sql, acc) do
    case Regex.run(@ws_re, sql) do
      [ws | _] ->
        do_tokenize(rest_after_match(sql, ws), [%{type: :whitespace, text: ws} | acc])

      nil ->
        case sql do
          <<c::utf8, rest::binary>> ->
            do_tokenize(rest, [%{type: :unknown, text: <<c::utf8>>} | acc])

          <<byte, rest::binary>> ->
            do_tokenize(rest, [%{type: :unknown, text: <<byte>>} | acc])
        end
    end
  end

  defp split_span(sql, kind) do
    len = count_span(sql, kind, 0)
    <<head::binary-size(^len), rest::binary>> = sql
    {head, rest}
  end

  defp count_span(<<c, rest::binary>>, :ws, n) when c in [?\s, ?\t, ?\n, ?\r],
    do: count_span(rest, :ws, n + 1)

  defp count_span(<<c, rest::binary>>, :ident, n)
       when c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?_,
       do: count_span(rest, :ident, n + 1)

  defp count_span(_rest, _kind, n), do: n

  defp split_number(sql) do
    int_len = count_digits(sql, 0)
    <<_::binary-size(^int_len), after_int::binary>> = sql

    total_len =
      case after_int do
        <<?., d, _::binary>> when d in ?0..?9 ->
          int_len + 1 + count_digits(binary_part(after_int, 1, byte_size(after_int) - 1), 0)

        _ ->
          int_len
      end

    <<num::binary-size(^total_len), rest::binary>> = sql
    {num, rest}
  end

  defp count_digits(<<c, rest::binary>>, n) when c in ?0..?9, do: count_digits(rest, n + 1)
  defp count_digits(_rest, n), do: n

  defp rest_after_match(sql, matched) do
    offset = byte_size(matched)
    :erlang.binary_part(sql, offset, byte_size(sql) - offset)
  end

  defp split_at_newline(sql) do
    case String.split(sql, "\n", parts: 2) do
      [line, rest] -> {line, rest}
      [line] -> {line, ""}
    end
  end

  @doc """
  Inserts `text` into multi-line `content` at `{row, col}` cursor.
  Returns `{updated_content, new_cursor}`.
  """
  @spec insert_text(String.t(), cursor(), String.t()) :: {String.t(), cursor()}
  def insert_text(content, {row, col}, text) do
    lines = String.split(content, "\n")
    row = max(0, min(length(lines) - 1, row))
    target_line = Enum.at(lines, row, "")

    col = max(0, min(String.length(target_line), col))
    prefix = String.slice(target_line, 0, col)
    suffix = String.slice(target_line, col..-1//1)

    inserted_lines = String.split(text, "\n")

    {new_lines, new_cursor} =
      case inserted_lines do
        [single] ->
          combined_prefix = String.normalize(prefix <> single, :nfc)
          combined_line = String.normalize(combined_prefix <> suffix, :nfc)
          {List.replace_at(lines, row, combined_line), {row, String.length(combined_prefix)}}

        [first | rest] ->
          {middle, [last]} = Enum.split(rest, max(0, length(rest) - 1))
          first_combined = String.normalize(prefix <> first, :nfc)
          last_prefix = String.normalize(last, :nfc)
          last_combined = String.normalize(last_prefix <> suffix, :nfc)

          {before_lines, after_lines} = Enum.split(lines, row)
          # after_lines contains target_line as first item, drop it
          tail_after = Enum.drop(after_lines, 1)

          updated =
            before_lines ++ [first_combined] ++ middle ++ [last_combined] ++ tail_after

          {updated, {row + length(inserted_lines) - 1, String.length(last_prefix)}}
      end

    {Enum.join(new_lines, "\n"), new_cursor}
  end

  @doc """
  Deletes the character before `{row, col}` cursor (backspace).
  Returns `{updated_content, new_cursor}`.
  """
  @spec backspace(String.t(), cursor()) :: {String.t(), cursor()}
  def backspace(content, {row, col}) do
    lines = String.split(content, "\n")
    row = max(0, min(length(lines) - 1, row))
    line = Enum.at(lines, row, "")
    col = max(0, min(String.length(line), col))

    cond do
      col > 0 ->
        prefix = String.slice(line, 0, col - 1)
        suffix = String.slice(line, col..-1//1)
        updated_lines = List.replace_at(lines, row, prefix <> suffix)
        {Enum.join(updated_lines, "\n"), {row, col - 1}}

      col == 0 and row > 0 ->
        prev_line = Enum.at(lines, row - 1, "")
        joined = prev_line <> line

        {before_prev, from_prev} = Enum.split(lines, row - 1)
        # from_prev has [prev_line, line | tail]
        tail = Enum.drop(from_prev, 2)

        updated_lines = before_prev ++ [joined] ++ tail
        {Enum.join(updated_lines, "\n"), {row - 1, String.length(prev_line)}}

      true ->
        {content, {row, col}}
    end
  end

  @doc """
  Deletes character at `{row, col}` cursor (delete key).
  Returns `{updated_content, cursor}`.
  """
  @spec delete_char(String.t(), cursor()) :: {String.t(), cursor()}
  def delete_char(content, {row, col}) do
    lines = String.split(content, "\n")
    row = max(0, min(length(lines) - 1, row))
    line = Enum.at(lines, row, "")
    col = max(0, min(String.length(line), col))
    line_len = String.length(line)

    cond do
      col < line_len ->
        prefix = String.slice(line, 0, col)
        suffix = String.slice(line, (col + 1)..-1//1)
        updated_lines = List.replace_at(lines, row, prefix <> suffix)
        {Enum.join(updated_lines, "\n"), {row, col}}

      col == line_len and row < length(lines) - 1 ->
        next_line = Enum.at(lines, row + 1, "")
        joined = line <> next_line

        {before_curr, from_curr} = Enum.split(lines, row)
        tail = Enum.drop(from_curr, 2)

        updated_lines = before_curr ++ [joined] ++ tail
        {Enum.join(updated_lines, "\n"), {row, col}}

      true ->
        {content, {row, col}}
    end
  end

  @doc """
  Kills text from `{row, col}` to the end of the current line (or joins the next line if at EOL).
  Returns `{updated_content, cursor}`.
  """
  @spec kill_to_line_end(String.t(), cursor()) :: {String.t(), cursor()}
  def kill_to_line_end(content, {row, col}) do
    lines = String.split(content, "\n")
    row = max(0, min(length(lines) - 1, row))
    line = Enum.at(lines, row, "")
    col = max(0, min(String.length(line), col))
    line_len = String.length(line)

    cond do
      col < line_len ->
        prefix = String.slice(line, 0, col)
        updated_lines = List.replace_at(lines, row, prefix)
        {Enum.join(updated_lines, "\n"), {row, col}}

      col == line_len and row < length(lines) - 1 ->
        next_line = Enum.at(lines, row + 1, "")
        {before_curr, from_curr} = Enum.split(lines, row)
        tail = Enum.drop(from_curr, 2)
        updated_lines = before_curr ++ [line <> next_line] ++ tail
        {Enum.join(updated_lines, "\n"), {row, col}}

      true ->
        {content, {row, col}}
    end
  end

  @doc """
  Moves cursor within `content` according to `direction`.
  """
  @spec move_cursor(String.t(), cursor(), atom()) :: cursor()
  def move_cursor(content, {row, col}, direction) do
    lines = String.split(content, "\n")
    total_rows = length(lines)
    row = max(0, min(total_rows - 1, row))
    line_len = String.length(Enum.at(lines, row, ""))

    case direction do
      :left ->
        if col > 0 do
          {row, col - 1}
        else
          if row > 0 do
            {row - 1, String.length(Enum.at(lines, row - 1, ""))}
          else
            {0, 0}
          end
        end

      :right ->
        if col < line_len do
          {row, col + 1}
        else
          if row < total_rows - 1 do
            {row + 1, 0}
          else
            {row, line_len}
          end
        end

      :up ->
        if row > 0 do
          target_row = row - 1
          target_len = String.length(Enum.at(lines, target_row, ""))
          {target_row, min(col, target_len)}
        else
          {0, min(col, line_len)}
        end

      :down ->
        if row < total_rows - 1 do
          target_row = row + 1
          target_len = String.length(Enum.at(lines, target_row, ""))
          {target_row, min(col, target_len)}
        else
          {row, min(col, line_len)}
        end

      :home ->
        {row, 0}

      :end ->
        {row, line_len}

      :page_up ->
        target_row = max(0, row - 10)
        target_len = String.length(Enum.at(lines, target_row, ""))
        {target_row, min(col, target_len)}

      :page_down ->
        target_row = min(total_rows - 1, row + 10)
        target_len = String.length(Enum.at(lines, target_row, ""))
        {target_row, min(col, target_len)}

      _other ->
        {row, min(col, line_len)}
    end
  end

  @doc """
  Moves cursor within `content` along visual rows of width `code_width` for
  vertical navigation (`:up`, `:down`, `:page_up`, `:page_down`), falling back
  to `move_cursor/3` for horizontal navigation.
  """
  @spec move_cursor_visual(String.t(), cursor(), atom(), pos_integer()) :: cursor()
  def move_cursor_visual(content, cursor, direction, code_width)
      when direction in [:up, :down, :page_up, :page_down] and is_integer(code_width) and
             code_width > 0 do
    layout = visual_layout(content, cursor, code_width)
    v_lines = layout.visual_lines
    {v_row, v_col} = layout.cursor_v_pos
    step = if direction in [:page_up, :page_down], do: 10, else: 1

    target_v_row =
      case direction do
        d when d in [:up, :page_up] -> max(0, v_row - step)
        d when d in [:down, :page_down] -> min(length(v_lines) - 1, v_row + step)
      end

    target_vl = Enum.at(v_lines, target_v_row)
    next_vl = Enum.at(v_lines, target_v_row + 1)

    has_next_continuation? =
      next_vl != nil and next_vl.logical_row == target_vl.logical_row and next_vl.continued?

    max_col =
      if has_next_continuation? and target_vl.end_col > target_vl.start_col do
        target_vl.end_col - 1
      else
        target_vl.end_col
      end

    {target_vl.logical_row, min(max_col, target_vl.start_col + v_col)}
  end

  def move_cursor_visual(content, cursor, direction, _code_width) do
    move_cursor(content, cursor, direction)
  end

  @doc """
  Computes line-number gutter digits for `line_count` logical lines.
  """
  @spec gutter_digits(non_neg_integer()) :: pos_integer()
  def gutter_digits(line_count) do
    max(3, String.length(Integer.to_string(max(1, line_count))))
  end

  @doc """
  Computes editor gutter, code width, and viewport height from `content` and `editor_area`.
  """
  @spec editor_metrics(String.t(), map()) :: %{
          digits: pos_integer(),
          gutter_width: pos_integer(),
          code_width: pos_integer(),
          body_height: pos_integer(),
          viewport_h: pos_integer()
        }
  def editor_metrics(content, editor_area) do
    line_count = count_lines(content)
    digits = gutter_digits(line_count)
    gutter_width = digits + 3
    body_height = max(1, Map.get(editor_area, :height, 10))
    viewport_h = max(1, body_height - 2)
    code_width = max(1, Map.get(editor_area, :width, 80) - 2 - gutter_width)

    %{
      digits: digits,
      gutter_width: gutter_width,
      code_width: code_width,
      body_height: body_height,
      viewport_h: viewport_h
    }
  end

  defp count_lines(content) when is_binary(content) do
    length(:binary.matches(content, "\n")) + 1
  end

  defp count_lines(content), do: content |> to_string() |> count_lines()

  @doc """
  Wraps logical lines of `content` to `code_width` without mutating `content` with
  `\\n`, returning visual line records and `{visual_row, visual_col}` cursor coordinates.
  """
  @spec visual_layout(String.t(), cursor(), pos_integer() | nil) :: %{
          visual_lines: [map()],
          cursor_v_pos: {non_neg_integer(), non_neg_integer()},
          gutter_width: pos_integer(),
          digits: pos_integer()
        }
  def visual_layout(content, cursor \\ {0, 0}, code_width \\ nil) do
    Strata.UI.Cache.fetch_latest(
      :sql_visual_layout_cache,
      {content, cursor, code_width},
      fn -> do_visual_layout(content, cursor, code_width) end
    )
  end

  defp do_visual_layout(content, cursor, code_width) do
    logical_lines = String.split(content || "", "\n")
    total_logical = length(logical_lines)
    digits = gutter_digits(total_logical)
    gutter_width = digits + 3
    cont_prefix = String.duplicate(" ", digits) <> " │ "

    {raw_r, raw_c} = cursor || {0, 0}
    cur_row = max(0, min(total_logical - 1, raw_r))
    cur_line_len = logical_lines |> Enum.at(cur_row, "") |> String.length()
    cur_col = max(0, min(cur_line_len, raw_c))

    wrap_w =
      if is_integer(code_width) and code_width > 0, do: code_width, else: nil

    {rev_vlines, cursor_v_pos, _v_idx} =
      logical_lines
      |> Enum.with_index()
      |> Enum.reduce({[], {0, 0}, 0}, fn {line, idx}, {acc, c_vpos, v_idx} ->
        line_num = String.pad_leading("#{idx + 1}", digits, " ")
        first_prefix = "#{line_num} │ "
        tokens = Strata.UI.Cache.fetch(:sql_tokens, line, 500, fn -> tokenize(line) end)
        line_len = String.length(line)

        ranges =
          visual_ranges_for_line(
            line_len,
            wrap_w,
            idx == cur_row,
            cur_col
          )

        last_seg_idx = length(ranges) - 1

        ranges
        |> Enum.with_index()
        |> Enum.reduce({acc, c_vpos, v_idx}, fn {{s_col, e_col}, seg_idx},
                                                {seg_acc, seg_cpos, cur_v_idx} ->
          continued? = seg_idx > 0
          prefix = if continued?, do: cont_prefix, else: first_prefix
          seg_text = String.slice(line, s_col, e_col - s_col)
          seg_tokens = slice_tokens(tokens, s_col, e_col)

          has_cursor? =
            idx == cur_row and
              ((cur_col >= s_col and cur_col < e_col) or
                 (seg_idx == last_seg_idx and cur_col == e_col))

          local_col = if has_cursor?, do: cur_col - s_col, else: nil
          next_cpos = if has_cursor?, do: {cur_v_idx, local_col}, else: seg_cpos

          vl = %{
            v_row: cur_v_idx,
            logical_row: idx,
            line_number: idx + 1,
            start_col: s_col,
            end_col: e_col,
            continued?: continued?,
            prefix: prefix,
            text: seg_text,
            tokens: seg_tokens,
            has_cursor?: has_cursor?,
            cursor_col: local_col
          }

          {[vl | seg_acc], next_cpos, cur_v_idx + 1}
        end)
      end)

    %{
      visual_lines: Enum.reverse(rev_vlines),
      cursor_v_pos: cursor_v_pos,
      gutter_width: gutter_width,
      digits: digits
    }
  end

  defp visual_ranges_for_line(0, _wrap_w, _is_cur_row?, _cur_col), do: [{0, 0}]

  defp visual_ranges_for_line(line_len, nil, _is_cur_row?, _cur_col), do: [{0, line_len}]

  defp visual_ranges_for_line(line_len, wrap_w, is_cur_row?, cur_col) do
    chunk_count = div(line_len + wrap_w - 1, wrap_w)

    base =
      Enum.map(0..(chunk_count - 1), fn i ->
        s = i * wrap_w
        {s, min(line_len, s + wrap_w)}
      end)

    if is_cur_row? and cur_col == line_len and rem(line_len, wrap_w) == 0 do
      base ++ [{line_len, line_len}]
    else
      base
    end
  end

  defp slice_tokens(tokens, start_col, end_col) do
    if end_col <= start_col do
      []
    else
      {rev_sliced, _pos} =
        Enum.reduce(tokens, {[], 0}, fn tok, {acc, pos} ->
          tok_len = String.length(tok.text)
          tok_end = pos + tok_len
          ov_start = max(pos, start_col)
          ov_end = min(tok_end, end_col)

          next_acc =
            if ov_end > ov_start do
              sliced_text = String.slice(tok.text, ov_start - pos, ov_end - ov_start)
              [%{tok | text: sliced_text} | acc]
            else
              acc
            end

          {next_acc, tok_end}
        end)

      Enum.reverse(rev_sliced)
    end
  end

  @doc """
  Computes `{scroll_top, max_top}` for an active `:query` tab inside `editor_area`
  in a single cached pass, preserving manual mouse scroll (`tab.scroll_offset`)
  while falling back to cursor auto-follow when `scroll_offset` is unset.
  """
  @spec scroll_bounds(map() | nil, map()) :: {non_neg_integer(), non_neg_integer()}
  def scroll_bounds(nil, _editor_area), do: {0, 0}

  def scroll_bounds(active_tab, editor_area) do
    content = Map.get(active_tab, :content, "") || ""
    cursor = Map.get(active_tab, :cursor, {0, 0}) || {0, 0}
    w = Map.get(editor_area, :width, 80)
    h = Map.get(editor_area, :height, 10)

    {max_top, v_row, vh} =
      Strata.UI.Cache.fetch_latest(:sql_scroll_bounds_cache, {content, cursor, w, h}, fn ->
        %{code_width: cw, viewport_h: vp_h} = editor_metrics(content, editor_area)
        v_layout = visual_layout(content, cursor, cw)
        total_v = length(v_layout.visual_lines)
        {cur_v_row, _} = v_layout.cursor_v_pos
        {max(0, total_v - vp_h), cur_v_row, vp_h}
      end)

    scroll_top =
      case Map.get(active_tab, :scroll_offset) do
        offset when is_integer(offset) and offset >= 0 ->
          min(offset, max_top)

        _ ->
          min(max(0, v_row - vh + 1), max_top)
      end

    {scroll_top, max_top}
  end

  @doc """
  Computes effective `scroll_top` for an active `:query` tab inside `editor_area`,
  preserving manual mouse scroll (`tab.scroll_offset`) while falling back to cursor
  auto-follow when `scroll_offset` is unset.
  """
  @spec effective_scroll_top(map() | nil, map()) :: non_neg_integer()
  def effective_scroll_top(active_tab, editor_area),
    do: active_tab |> scroll_bounds(editor_area) |> elem(0)

  @doc """
  Returns the maximum vertical scroll offset for `active_tab` inside `editor_area`.
  """
  @spec max_scroll_offset(map() | nil, map()) :: non_neg_integer()
  def max_scroll_offset(active_tab, editor_area),
    do: active_tab |> scroll_bounds(editor_area) |> elem(1)
end
