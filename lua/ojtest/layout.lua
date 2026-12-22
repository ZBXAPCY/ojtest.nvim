-- Copyright (C) 2026 ZBXAPCY
-- SPDX-License-Identifier: GPL-3.0-or-later
-- Pure panel geometry math.  Kept separate from the UI state so width ratio
-- allocation can be verified without creating windows.

local M = {}

local function resolve_ratios(ratios, defaults)
  local r = ratios
  if type(r) ~= 'table' or type(r[1]) ~= 'number' or type(r[2]) ~= 'number'
    or type(r[3]) ~= 'number' or r[1] <= 0 or r[2] <= 0 or r[3] <= 0 then
    r = defaults
  end
  if type(r) ~= 'table' or type(r[1]) ~= 'number' or type(r[2]) ~= 'number'
    or type(r[3]) ~= 'number' or r[1] <= 0 or r[2] <= 0 or r[3] <= 0 then
    r = { 1, 1, 1 }
  end
  local sum = r[1] + r[2] + r[3]
  if sum <= 0 or sum ~= sum or sum == math.huge then
    r = { 1, 1, 1 }
    sum = 3
  end
  return r, sum
end

local function allocate_widths(total, r, sum)
  local quotas = { total * r[1] / sum, total * r[2] / sum, total * r[3] / sum }
  local widths = {
    math.max(1, math.floor(quotas[1])),
    math.max(1, math.floor(quotas[2])),
    math.max(1, math.floor(quotas[3])),
  }
  local used = widths[1] + widths[2] + widths[3]
  -- Largest-remainder allocation.  Compare the *unfilled quota* rather than
  -- the raw fractional part: once a window receives its bonus column its
  -- quota is satisfied, so it must not keep winning the next bonus (which
  -- used to skew a 4:4:7 ratio into 2:2:6 at a total width of 10).
  -- On an exact tie, give the bonus to the currently narrower window.
  local eps = 1e-9 * math.max(1, total)
  while used < total do
    local best
    for i = 1, 3 do
      if best == nil then
        best = i
      else
        local di = quotas[i] - widths[i]
        local db = quotas[best] - widths[best]
        if di > db + eps or (math.abs(di - db) <= eps and widths[i] < widths[best]) then
          best = i
        end
      end
    end
    widths[best] = widths[best] + 1
    used = used + 1
  end
  while used > total do
    local best, best_w = -1, 1
    for i = 1, 3 do
      if widths[i] > 1 and widths[i] > best_w then
        best, best_w = i, widths[i]
      end
    end
    if best == -1 then
      break
    end
    widths[best] = widths[best] - 1
    used = used - 1
  end
  return widths
end

function M.metrics(args)
  args = args or {}
  local columns = tonumber(args.columns) or 80
  if columns < 7 then
    return nil, 'too_narrow'
  end
  -- Width = digits(sample count) + 1 space + 3 status columns.  The width is
  -- derived, not persisted, and changes as samples are added or removed.
  local sample_count = tonumber(args.sample_count) or 0
  if sample_count < 0 then
    sample_count = 0
  end
  local list_w = #tostring(math.floor(sample_count)) + 4
  local max_list = columns - 6
  if list_w > max_list then
    list_w = math.max(1, max_list)
  end
  local total = columns - list_w - 3
  if total < 3 then
    return nil, 'too_narrow'
  end

  local def_height = tonumber(args.panel_height) or 8
  local max_height = math.max(1, math.floor(tonumber(args.max_height) or def_height))
  local height = math.max(1, math.min(math.floor(def_height), max_height))
  local r, sum = resolve_ratios(args.ratios, args.default_ratios)
  return {
    height = height,
    list_width = list_w,
    widths = allocate_widths(total, r, sum),
  }
end

return M
