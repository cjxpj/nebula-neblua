-- neblua 桥接：常驻 Lua 进程，通过标准输入输出上的换行 JSON 与词库通信。

local pack = table.pack or function(...) return { n = select('#', ...), ... } end
local unpack = table.unpack or unpack

local real_stdout = io.stdout
local raw_stdout_write = real_stdout.write
local function write_line(line)
  raw_stdout_write(real_stdout, line .. '\n')
  real_stdout:flush()
end

local JSON_NULL = {}
local refs = {}
local ref_ids = setmetatable({}, { __mode = 'k' })
local ref_seq = 0

-- 把函数 / 表 / 线程等非 JSON 值登记为引用，返回引用编号与 Lua 类型名。
local function ref_object(v)
  local id = ref_ids[v]
  if not id then
    ref_seq = ref_seq + 1
    id = 'r' .. ref_seq
    ref_ids[v] = id
    refs[id] = v
  end
  return id, type(v)
end

local escapes = {
  ['"'] = '\\"',
  ['\\'] = '\\\\',
  ['\b'] = '\\b',
  ['\f'] = '\\f',
  ['\n'] = '\\n',
  ['\r'] = '\\r',
  ['\t'] = '\\t',
}

-- 清洗非法 UTF-8 字节（如系统 ANSI 路径），保证协议帧始终是合法 UTF-8。
local function sanitize_utf8(s)
  if not s:find('[\128-\255]') then return s end
  local out = {}
  local i, len = 1, #s
  while i <= len do
    local b = s:byte(i)
    local n = 0
    if b < 0x80 then
      n = 1
    elseif b >= 0xC2 and b <= 0xDF then
      n = 2
    elseif b >= 0xE0 and b <= 0xEF then
      n = 3
    elseif b >= 0xF0 and b <= 0xF4 then
      n = 4
    end
    local valid = n > 0 and i + n - 1 <= len
    if valid and n > 1 then
      for k = 1, n - 1 do
        local c = s:byte(i + k)
        if c < 0x80 or c > 0xBF then
          valid = false
          break
        end
      end
      if valid and n == 3 then
        local b2 = s:byte(i + 1)
        if (b == 0xE0 and b2 < 0xA0) or (b == 0xED and b2 >= 0xA0) then valid = false end
      elseif valid and n == 4 then
        local b2 = s:byte(i + 1)
        if (b == 0xF0 and b2 < 0x90) or (b == 0xF4 and b2 >= 0x90) then valid = false end
      end
    end
    if valid then
      out[#out + 1] = s:sub(i, i + n - 1)
      i = i + n
    else
      out[#out + 1] = '?'
      i = i + 1
    end
  end
  return table.concat(out)
end

-- 编码 JSON 字符串（控制字符与引号、反斜杠转义，UTF-8 原样输出）。
local function encode_string(s)
  s = sanitize_utf8(s)
  return '"' .. s:gsub('[%c\\"]', function(c)
    local e = escapes[c]
    if e then return e end
    return string.format('\\u%04x', string.byte(c))
  end) .. '"'
end

-- 编码数字：整数原样输出，浮点保留可往返精度，NaN / Inf 输出 null。
local function encode_number(v)
  if v ~= v or v == math.huge or v == -math.huge then return 'null' end
  if math.type and math.type(v) == 'integer' then
    return string.format('%d', v)
  end
  if v == math.floor(v) and math.abs(v) < 1e15 then
    return string.format('%d', v)
  end
  local s = string.format('%.14g', v)
  if tonumber(s) ~= v then s = string.format('%.17g', v) end
  return s
end

local encode_value

-- 编码引用对象：{"$nebula_ref":"r1","$nebula_type":"function"}。
local function encode_ref(v)
  local id, kind = ref_object(v)
  return '{"$nebula_ref":' .. encode_string(id) .. ',"$nebula_type":' .. encode_string(kind) .. '}'
end

-- 递归编码 Lua 值：序列转数组、字符串键表转对象，循环引用与函数转引用对象。
encode_value = function(v, seen, depth)
  local tv = type(v)
  if v == nil or v == JSON_NULL then
    return 'null'
  elseif tv == 'boolean' then
    return v and 'true' or 'false'
  elseif tv == 'number' then
    return encode_number(v)
  elseif tv == 'string' then
    return encode_string(v)
  elseif tv == 'table' then
    if seen[v] then return encode_ref(v) end
    if depth > 200 then error('结果嵌套过深，无法序列化', 0) end
    local count, max, seq = 0, 0, true
    for k in pairs(v) do
      count = count + 1
      if math.type and math.type(k) == 'integer' and k >= 1 then
        if k > max then max = k end
      else
        seq = false
      end
    end
    if count == 0 then return '{}' end
    if seq and max == count then
      seen[v] = true
      local parts = {}
      for i = 1, count do
        parts[i] = encode_value(v[i], seen, depth + 1)
      end
      seen[v] = nil
      return '[' .. table.concat(parts, ',') .. ']'
    end
    seen[v] = true
    local parts = {}
    for k, val in pairs(v) do
      local kt = type(k)
      if kt == 'string' or kt == 'number' or kt == 'boolean' then
        local key = kt == 'string' and k or tostring(k)
        parts[#parts + 1] = encode_string(key) .. ':' .. encode_value(val, seen, depth + 1)
      end
    end
    seen[v] = nil
    return '{' .. table.concat(parts, ',') .. '}'
  else
    return encode_ref(v)
  end
end

local function encode_frame(frame)
  return encode_value(frame, {}, 0)
end

local function json_error(pos, msg)
  error(string.format('JSON 解析失败（位置 %d）：%s', pos, msg), 0)
end

local function skip_ws(s, pos)
  while true do
    local b = string.byte(s, pos)
    if b == 32 or b == 9 or b == 10 or b == 13 then
      pos = pos + 1
    else
      return pos
    end
  end
end

-- 把 Unicode 码点编码为 UTF-8 字符串。
local function utf8_char(cp)
  if cp < 0x80 then
    return string.char(cp)
  elseif cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
  elseif cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 0x1000), 0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
  else
    return string.char(
      0xF0 + math.floor(cp / 0x40000),
      0x80 + math.floor(cp / 0x1000) % 0x40,
      0x80 + math.floor(cp / 0x40) % 0x40,
      0x80 + cp % 0x40
    )
  end
end

local function parse_string(s, pos)
  local i = pos + 1
  local out = {}
  while true do
    local b = string.byte(s, i)
    if b == nil then json_error(i, '字符串未结束') end
    if b == 34 then
      return table.concat(out), i + 1
    elseif b == 92 then
      local n = string.byte(s, i + 1)
      if n == nil then json_error(i, '转义未结束') end
      local c = string.char(n)
      if c == '"' or c == '\\' or c == '/' then
        out[#out + 1] = c
        i = i + 2
      elseif c == 'b' then
        out[#out + 1] = '\b'
        i = i + 2
      elseif c == 'f' then
        out[#out + 1] = '\f'
        i = i + 2
      elseif c == 'n' then
        out[#out + 1] = '\n'
        i = i + 2
      elseif c == 'r' then
        out[#out + 1] = '\r'
        i = i + 2
      elseif c == 't' then
        out[#out + 1] = '\t'
        i = i + 2
      elseif c == 'u' then
        local hex = s:sub(i + 2, i + 5)
        if #hex < 4 or not hex:match('^%x%x%x%x$') then json_error(i, '非法 Unicode 转义') end
        local cp = tonumber(hex, 16)
        i = i + 6
        if cp >= 0xD800 and cp <= 0xDBFF and s:sub(i, i + 1) == '\\u' then
          local hex2 = s:sub(i + 2, i + 5)
          local low = #hex2 == 4 and hex2:match('^%x%x%x%x$') and tonumber(hex2, 16) or nil
          if low and low >= 0xDC00 and low <= 0xDFFF then
            cp = 0x10000 + (cp - 0xD800) * 0x400 + (low - 0xDC00)
            i = i + 6
          end
        end
        out[#out + 1] = utf8_char(cp)
      else
        json_error(i, '未知转义字符')
      end
    else
      local j = i
      while true do
        local nb = string.byte(s, j)
        if nb == nil or nb == 34 or nb == 92 then break end
        j = j + 1
      end
      out[#out + 1] = s:sub(i, j - 1)
      i = j
    end
  end
end

local function parse_number(s, pos)
  local rest = s:sub(pos)
  local num = rest:match('^-?%d+%.?%d*[eE][+-]?%d+')
    or rest:match('^-?%d+%.%d+')
    or rest:match('^-?%d+')
  if not num then json_error(pos, '非法数字') end
  local v = tonumber(num)
  if v == nil then json_error(pos, '非法数字') end
  return v, pos + #num
end

local parse_value

local function parse_array(s, pos)
  local out = {}
  pos = skip_ws(s, pos)
  if s:sub(pos, pos) == ']' then return out, pos + 1 end
  local i = 0
  while true do
    local val
    val, pos = parse_value(s, pos)
    i = i + 1
    out[i] = val
    pos = skip_ws(s, pos)
    local c = s:sub(pos, pos)
    if c == ']' then return out, pos + 1 end
    if c ~= ',' then json_error(pos, '数组缺少逗号或 ]') end
    pos = pos + 1
  end
end

local function parse_object(s, pos)
  local out = {}
  pos = skip_ws(s, pos)
  if s:sub(pos, pos) == '}' then return out, pos + 1 end
  while true do
    pos = skip_ws(s, pos)
    if s:sub(pos, pos) ~= '"' then json_error(pos, '对象键必须是字符串') end
    local key
    key, pos = parse_string(s, pos)
    pos = skip_ws(s, pos)
    if s:sub(pos, pos) ~= ':' then json_error(pos, '对象缺少冒号') end
    pos = pos + 1
    local val
    val, pos = parse_value(s, pos)
    out[key] = val
    pos = skip_ws(s, pos)
    local c = s:sub(pos, pos)
    if c == '}' then return out, pos + 1 end
    if c ~= ',' then json_error(pos, '对象缺少逗号或 }') end
    pos = pos + 1
  end
end

parse_value = function(s, pos)
  pos = skip_ws(s, pos)
  local c = s:sub(pos, pos)
  if c == '' then json_error(pos, '意外结束') end
  if c == '{' then return parse_object(s, pos + 1) end
  if c == '[' then return parse_array(s, pos + 1) end
  if c == '"' then return parse_string(s, pos) end
  if c == 't' then
    if s:sub(pos, pos + 3) == 'true' then return true, pos + 4 end
    json_error(pos, '非法字面量')
  elseif c == 'f' then
    if s:sub(pos, pos + 4) == 'false' then return false, pos + 5 end
    json_error(pos, '非法字面量')
  elseif c == 'n' then
    if s:sub(pos, pos + 3) == 'null' then return JSON_NULL, pos + 4 end
    json_error(pos, '非法字面量')
  end
  return parse_number(s, pos)
end

local function decode(text)
  local val, pos = parse_value(text, 1)
  pos = skip_ws(text, pos)
  if pos <= #text then json_error(pos, '多余内容') end
  return val
end

-- 把 JSON 解码结果还原为 Lua 值：null 变 nil，引用对象还原为登记的原值。
local function from_json(v)
  if v == JSON_NULL then return nil end
  local tv = type(v)
  if tv ~= 'table' then return v end
  local marker = v['$nebula_ref']
  if type(marker) == 'string' then
    local target = refs[marker]
    if target == nil then error('引用不存在或已失效：' .. marker, 0) end
    return target
  end
  local out = {}
  for k, val in pairs(v) do
    out[k] = from_json(val)
  end
  return out
end

local function args_of(v)
  local t = from_json(v)
  if type(t) ~= 'table' then return {} end
  return t
end

local function max_index(t)
  local max = 0
  for k in pairs(t) do
    if type(k) == 'number' and k == math.floor(k) and k > max then
      max = k
    end
  end
  return max
end

local function send_frame(frame)
  write_line(encode_frame(frame))
end

-- 把日志作为协议帧发给词库，避免污染标准输入输出协议。
local function send_log(text)
  send_frame({ type = 'log', text = tostring(text) })
end

local function join_args(...)
  local n = select('#', ...)
  local parts = {}
  for i = 1, n do parts[i] = tostring(select(i, ...)) end
  return table.concat(parts, '\t')
end

print = function(...)
  send_log(join_args(...))
end

io.write = function(...)
  send_log((join_args(...):gsub('\n$', '')))
  return real_stdout
end

local stdin = io.stdin

local function read_line()
  while true do
    local line = stdin:read('*l')
    if line == nil then return nil end
    line = line:gsub('\r$', '')
    if line ~= '' then return line end
  end
end

local function parse_line(line)
  local ok, msg = pcall(decode, line)
  if not ok then
    send_log('无法解析请求：' .. tostring(msg))
    return nil
  end
  if type(msg) ~= 'table' then
    send_log('请求格式无效')
    return nil
  end
  return msg
end

local callback_results = {}
local callback_seq = 0
local handle_request

-- 同步调用词库回调：等待期间继续处理重入的请求（回调里再次调用 neblua）。
local function wait_callback(id)
  local cached = callback_results[id]
  if cached then
    callback_results[id] = nil
    if cached.ok then return from_json(cached.data) end
    error(cached.error or '回调执行失败', 0)
  end
  while true do
    local line = read_line()
    if line == nil then error('桥接输入已关闭', 0) end
    local msg = parse_line(line)
    if msg ~= nil then
      if msg.type == 'callback_result' then
        if msg.id == id then
          if msg.ok then return from_json(msg.data) end
          error(msg.error or '回调执行失败', 0)
        else
          callback_results[msg.id] = msg
        end
      elseif msg.type ~= nil then
        handle_request(msg)
      end
    end
  end
end

-- 生成一个把实参转发给词库回调的 Lua 函数。
local function make_callback(name)
  return function(...)
    callback_seq = callback_seq + 1
    local id = callback_seq
    local args = pack(...)
    local list = {}
    for i = 1, args.n do list[i] = args[i] end
    send_frame({ type = 'callback', id = id, cb = name, args = list })
    return wait_callback(id)
  end
end

local base_path = package.path

-- 解析点路径（如 math.max）读取全局值，缺失返回 nil。
local function resolve_path(path)
  if type(path) ~= 'string' or path == '' then error('名称不能为空', 0) end
  local cur = _G
  local start = 1
  while true do
    local dot = string.find(path, '.', start, true)
    local seg = dot and string.sub(path, start, dot - 1) or string.sub(path, start)
    if seg == '' then error('名称不合法：' .. path, 0) end
    if type(cur) ~= 'table' then return nil end
    cur = cur[seg]
    if cur == nil then return nil end
    if not dot then return cur end
    start = dot + 1
  end
end

-- 为代码块创建环境：args / callback 局部可见，读写其余变量仍落到全局表。
local function make_env(args, callback)
  return setmetatable({ args = args, callback = callback }, { __index = _G, __newindex = _G })
end

local function dispatch(msg)
  local t = msg.type
  if t == 'info' then
    return { version = _VERSION }
  elseif t == 'exec' or t == 'eval' then
    local code = tostring(msg.code or msg.expr or '')
    local args = args_of(msg.args)
    local cb
    if type(msg.callback) == 'string' and msg.callback ~= '' then
      cb = make_callback(msg.callback)
    end
    local env = make_env(args, cb)
    local source = code
    if t == 'eval' then source = 'return (' .. code .. ')' end
    local fn, err = load(source, '=(neblua)', 't', env)
    if not fn then error(err, 0) end
    local results = pack(pcall(fn))
    if not results[1] then error(results[2], 0) end
    return results[2]
  elseif t == 'get' then
    return resolve_path(msg.name)
  elseif t == 'set' then
    local name = msg.name
    if type(name) ~= 'string' or name == '' then error('名称不能为空', 0) end
    _G[name] = from_json(msg.value)
    return nil
  elseif t == 'globals' then
    return _G
  elseif t == 'call' then
    local target = from_json(msg.target)
    if type(target) == 'string' then
      local path = target
      target = resolve_path(path)
      if target == nil then error('函数不存在：' .. path, 0) end
    end
    if type(target) ~= 'function' then error('目标不是函数', 0) end
    local args = args_of(msg.args)
    if type(msg.callback) == 'string' and msg.callback ~= '' then
      local cb = make_callback(msg.callback)
      local replaced = false
      local n = max_index(args)
      for i = 1, n do
        if args[i] == '$回调' or args[i] == '@回调' then
          args[i] = cb
          replaced = true
        end
      end
      if not replaced then args[n + 1] = cb end
    end
    local n = max_index(args)
    local results = pack(pcall(target, unpack(args, 1, n)))
    if not results[1] then error(results[2], 0) end
    return results[2]
  elseif t == 'require' then
    local name = msg.name
    if type(name) ~= 'string' or name == '' then error('模块名不能为空', 0) end
    local ok, mod = pcall(require, name)
    if not ok then error(mod, 0) end
    return mod
  elseif t == 'setpath' then
    local path = msg.path
    if type(path) == 'string' and path ~= '' then
      package.path = path
    else
      package.path = base_path
    end
    return package.path
  else
    error('未知请求类型：' .. tostring(t), 0)
  end
end

local function respond(id, value)
  if value == nil then
    send_frame({ id = id, ok = true })
    return
  end
  local ok, line = pcall(encode_frame, { id = id, ok = true, data = value })
  if ok then
    write_line(line)
    return
  end
  local ok2, line2 = pcall(encode_frame, {
    id = id,
    ok = false,
    error = '结果无法序列化为 JSON：' .. tostring(line),
  })
  if ok2 then write_line(line2) end
end

local function respond_error(id, err)
  local ok, line = pcall(encode_frame, { id = id, ok = false, error = tostring(err) })
  if ok then write_line(line) end
end

handle_request = function(msg)
  local ok, result = xpcall(function() return dispatch(msg) end, function(e)
    return debug.traceback(tostring(e), 2)
  end)
  if ok then
    respond(msg.id, result)
  else
    respond_error(msg.id, result)
  end
end

_G.nebula = {
  call = function(name, ...)
    local fn = make_callback(tostring(name))
    return fn(...)
  end,
  log = function(...)
    send_log(join_args(...))
  end,
}

send_frame({ type = 'ready', version = _VERSION })

while true do
  local line = read_line()
  if line == nil then break end
  local msg = parse_line(line)
  if msg ~= nil then
    if msg.type == 'callback_result' then
      callback_results[msg.id] = msg
    elseif msg.type ~= nil then
      handle_request(msg)
    end
  end
end
