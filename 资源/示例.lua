local M = {}

function M.add(a, b)
  return a + b
end

function M.object()
  return { ["名称"] = "星云", ["列表"] = { 1, 2, 3 } }
end

function M.callback(value, fn)
  return fn(value)
end

return M
