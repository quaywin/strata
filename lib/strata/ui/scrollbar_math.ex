defmodule Strata.UI.ScrollbarMath do
  @moduledoc """
  Pure scrollbar thumb/track geometry shared by hover pointer shapes and
  interactive drag/click handling across DataGrid, SQL Editor, Inspector,
  and AI Chat Panel.
  """

  @doc """
  Computes `{thumb_start, thumb_len}` within a track of length `track_len`
  for a scrollbar whose `max_scroll` matches Ratatui's `content_length`.

  Matches Ratatui's default `viewport_content_length` behavior (full scrollbar
  area length: `track_len + 2` when begin/end arrows are rendered, or
  `track_len` otherwise).
  """
  @spec thumb(non_neg_integer(), non_neg_integer(), non_neg_integer(), keyword()) ::
          {non_neg_integer(), pos_integer()}
  def thumb(track_len, max_scroll, pos, opts \\ [])

  def thumb(track_len, max_scroll, pos, opts) when track_len > 0 and max_scroll > 0 do
    arrows? = Keyword.get(opts, :arrows?, true)

    vcl =
      Keyword.get(opts, :viewport_content_length) ||
        if(arrows?, do: track_len + 2, else: track_len)

    denom = max(1, max_scroll + vcl - 1)
    thumb_len = max(1, min(track_len, round(track_len * vcl / denom)))
    max_start = max(0, track_len - thumb_len)
    clamped = pos |> max(0) |> min(max(0, max_scroll - 1))

    thumb_start =
      if max_start == 0 or max_scroll <= 1 do
        0
      else
        round(clamped * track_len / denom) |> max(0) |> min(max_start)
      end

    {thumb_start, thumb_len}
  end

  def thumb(track_len, _max_scroll, _pos, _opts), do: {0, max(1, track_len)}

  @doc """
  Converts a thumb start offset `thumb_start` inside `track_len` back to a
  scroll position in `0..max_scroll`.
  """
  @spec pos_for_thumb(non_neg_integer(), non_neg_integer(), integer(), keyword()) ::
          non_neg_integer()
  def pos_for_thumb(track_len, max_scroll, thumb_start, opts \\ [])

  def pos_for_thumb(track_len, max_scroll, thumb_start, opts)
      when track_len > 0 and max_scroll > 0 do
    {_t, thumb_len} = thumb(track_len, max_scroll, 0, opts)
    max_start = track_len - thumb_len
    arrows? = Keyword.get(opts, :arrows?, true)

    vcl =
      Keyword.get(opts, :viewport_content_length) ||
        if(arrows?, do: track_len + 2, else: track_len)

    denom = max(1, max_scroll + vcl - 1)

    cond do
      max_start <= 0 -> 0
      thumb_start <= 0 -> 0
      thumb_start >= max_start -> max_scroll
      true -> round(thumb_start * denom / track_len) |> max(0) |> min(max_scroll)
    end
  end

  def pos_for_thumb(_track_len, _max_scroll, _thumb_start, _opts), do: 0

  @doc """
  Hit-tests a pointer coordinate `{x, y}` against a vertical right-edge scrollbar
  covering `rect`. Returns `:none`, `{:arrow, -1 | 1}`, `{:thumb, grab_offset, track_len}`,
  or `{:track, target_pos, track_len}`.
  """
  @spec hit_vertical(
          integer(),
          integer(),
          map(),
          non_neg_integer(),
          non_neg_integer(),
          keyword()
        ) ::
          :none
          | {:arrow, -1 | 1}
          | {:thumb, non_neg_integer(), pos_integer()}
          | {:track, non_neg_integer(), pos_integer()}
  def hit_vertical(x, y, %{x: rx, y: ry, width: rw, height: rh}, max_scroll, pos, opts \\ []) do
    on_col? = rw > 0 and x == rx + rw - 1
    hit_axis(on_col?, y, ry, rh, max_scroll, pos, opts)
  end

  @doc """
  Hit-tests a pointer coordinate `{x, y}` against a horizontal bottom-edge scrollbar
  covering `rect`. Returns `:none`, `{:arrow, -1 | 1}`, `{:thumb, grab_offset, track_len}`,
  or `{:track, target_pos, track_len}`.
  """
  @spec hit_horizontal(
          integer(),
          integer(),
          map(),
          non_neg_integer(),
          non_neg_integer(),
          keyword()
        ) ::
          :none
          | {:arrow, -1 | 1}
          | {:thumb, non_neg_integer(), pos_integer()}
          | {:track, non_neg_integer(), pos_integer()}
  def hit_horizontal(x, y, %{x: rx, y: ry, width: rw, height: rh}, max_scroll, pos, opts \\ []) do
    on_row? = rh > 0 and y == ry + rh - 1
    hit_axis(on_row?, x, rx, rw, max_scroll, pos, opts)
  end

  defp hit_axis(on_edge?, coord, start, size, max_scroll, pos, opts) do
    arrows? = Keyword.get(opts, :arrows?, true)
    in_bounds? = size > 0 and coord >= start and coord < start + size
    effective_arrows? = arrows? and size >= 3

    cond do
      not (on_edge? and in_bounds? and max_scroll > 0) ->
        :none

      effective_arrows? and coord == start ->
        {:arrow, -1}

      effective_arrows? and coord == start + size - 1 ->
        {:arrow, 1}

      true ->
        {track_origin, track_len} =
          if effective_arrows?, do: {start + 1, size - 2}, else: {start, max(1, size)}

        thumb_opts = [arrows?: effective_arrows?]
        rel = coord - track_origin
        {thumb_start, thumb_len} = thumb(track_len, max_scroll, pos, thumb_opts)

        if rel >= thumb_start and rel < thumb_start + thumb_len do
          {:thumb, rel - thumb_start, track_len}
        else
          target_start = rel - div(thumb_len, 2)
          {:track, pos_for_thumb(track_len, max_scroll, target_start, thumb_opts), track_len}
        end
    end
  end
end
