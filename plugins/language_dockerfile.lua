-- mod-version:3
local syntax = require "core.syntax"

-- Instructions are not case-sensitive: "run" -> "[Rr][Uu][Nn]"
local function ci(word)
  return (word:gsub("%a", function(c)
    return "[" .. c:upper() .. c:lower() .. "]"
  end))
end

local function join(...)
  local result = {}
  for _, list in ipairs({ ... }) do
    for _, item in ipairs(list) do
      table.insert(result, item)
    end
  end
  return result
end

-- Inside an instruction, no pattern may consume the final "\n", as it is what
-- ends the instruction. Use [ \t] and [^\n] rather than %s and ".".
-- Comment lines are allowed between continued lines. Unlike the other patterns,
-- this one has to consume the "\n" so the instruction carries on.
local comment_line = { pattern = "^[ \t]*#.*", type = "comment" }

local common = {
  { pattern = "[ \t]+",                    type = "normal"   },
  { pattern = "\\%f[\n]",                  type = "operator" },
  { pattern = "\\[^\n]",                   type = "normal"   },
  { pattern = { '"', '"', '\\' },          type = "string"   },
  { pattern = { "'", "'", '\\' },          type = "string"   },
  { pattern = "%${[^}\n]*}",               type = "keyword2" },
  { pattern = "%$[%a_][%w_]*",             type = "keyword2" },
  { pattern = "%$[%d@#%?%$!%*%-]",         type = "keyword2" },
  -- flags, such as --from= or --mount=
  { pattern = "%f[^ \t\0]%-%-?%a[%w%-]*",  type = "function" },
}

local words = {
  -- key=value
  { pattern = "[%a_][%w_%.%-]*%f[=]",           type = "keyword2" },
  { pattern = "%f[%w_%.%/]%d[%d%.]*%f[^%w_%.]", type = "number"   },
  { pattern = "[%a_][%w_%-]*",                  type = "symbol"   },
}

local shell_symbols = {
  ["if"]       = "keyword",
  ["then"]     = "keyword",
  ["elif"]     = "keyword",
  ["else"]     = "keyword",
  ["fi"]       = "keyword",
  ["case"]     = "keyword",
  ["in"]       = "keyword",
  ["esac"]     = "keyword",
  ["for"]      = "keyword",
  ["while"]    = "keyword",
  ["until"]    = "keyword",
  ["do"]       = "keyword",
  ["done"]     = "keyword",
  ["break"]    = "keyword",
  ["continue"] = "keyword",
  ["function"] = "keyword",
  ["return"]   = "keyword",
  ["cd"]       = "keyword",
  ["echo"]     = "keyword",
  ["eval"]     = "keyword",
  ["exec"]     = "keyword",
  ["exit"]     = "keyword",
  ["export"]   = "keyword",
  ["local"]    = "keyword",
  ["printf"]   = "keyword",
  ["read"]     = "keyword",
  ["set"]      = "keyword",
  ["shift"]    = "keyword",
  ["source"]   = "keyword",
  ["test"]     = "keyword",
  ["trap"]     = "keyword",
  ["unset"]    = "keyword",
  ["true"]     = "literal",
  ["false"]    = "literal",
}

local shell_patterns = join({
  comment_line,
  -- "#" only starts a comment at the beginning of a word
  { pattern = "%f[^ \t\0]#[^\n]*",   type = "comment"  },
}, common, {
  { pattern = "<<<",                 type = "operator" },
  { pattern = "[!<>|&;=%[%]%(%){}]", type = "operator" },
}, words)

local heredoc_body = { patterns = shell_patterns, symbols = shell_symbols }

-- The closing delimiter can't be captured from the opening one, so the common
-- names get their own rule and any other uppercase name shares a generic one.
local heredocs = {}
for _, delimiter in ipairs({ "EOF", "EOT", "[%u_][%u%d_]*" }) do
  table.insert(heredocs, {
    pattern = {
      "<<%-?[\"']?" .. delimiter .. "%f[^%w_][\"']?",
      "^[ \t]*" .. delimiter .. "%f[\n]"
    },
    syntax = heredoc_body,
    type = "operator"
  })
end

local shell = {
  patterns = join(heredocs, shell_patterns),
  symbols = shell_symbols
}

local healthcheck = {
  patterns = join({
    { pattern = "%f[^ \t]" .. ci("cmd") .. "%f[%s]",  type = "keyword" },
    { pattern = "%f[^ \t]" .. ci("none") .. "%f[%s]", type = "keyword" },
  }, shell.patterns),
  symbols = shell_symbols
}

local arguments = {
  patterns = join(heredocs, { comment_line }, common, {
    { pattern = "[=:@,%[%]]", type = "operator" },
  }, words),
  symbols = {
    ["true"]  = "literal",
    ["false"] = "literal",
  }
}

local from = {
  patterns = join({
    { pattern = "%f[^ \t]" .. ci("as") .. "%f[%s]", type = "keyword" },
  }, arguments.patterns),
  symbols = arguments.symbols
}

local instructions = {
  { "ADD",         arguments   },
  { "ARG",         arguments   },
  { "CMD",         shell       },
  { "COPY",        arguments   },
  { "ENTRYPOINT",  shell       },
  { "ENV",         arguments   },
  { "EXPOSE",      arguments   },
  { "FROM",        from        },
  { "HEALTHCHECK", healthcheck },
  { "LABEL",       arguments   },
  { "MAINTAINER",  arguments   },
  { "RUN",         shell       },
  { "SHELL",       arguments   },
  { "STOPSIGNAL",  arguments   },
  { "USER",        arguments   },
  { "VOLUME",      arguments   },
  { "WORKDIR",     arguments   },
}

local patterns = {}

-- parser directives
for _, directive in ipairs({ "syntax", "escape", "check" }) do
  table.insert(patterns, {
    pattern = "^#[ \t]*()" .. ci(directive) .. "()[ \t]*()=()[^\n]*",
    type = { "comment", "keyword", "comment", "operator", "string" }
  })
end

table.insert(patterns, { pattern = "^[ \t]*#[^\n]*", type = "comment" })

for _, instruction in ipairs(instructions) do
  local name, args = ci(instruction[1]), instruction[2]
  for _, prefix in ipairs({ "", ci("onbuild") .. "[ \t]+" }) do
    table.insert(patterns, {
      pattern = { "^[ \t]*" .. prefix .. name .. "%f[%s]", "\n", "\\" },
      syntax = args,
      type = "keyword"
    })
  end
end

-- ONBUILD followed by an instruction on a continuation line
table.insert(patterns, {
  pattern = "^[ \t]*" .. ci("onbuild") .. "%f[%s]",
  type = "keyword"
})

syntax.add {
  name = "Dockerfile",
  files = {
    PATHSEP .. "[Dd]ockerfile$",
    PATHSEP .. "[Dd]ockerfile%.[%w_%-]+$",
    "%.[Dd]ockerfile$",
    PATHSEP .. "Containerfile$",
  },
  headers = "^#[ \t]*syntax[ \t]*=[ \t]*docker/dockerfile",
  comment = "#",
  -- the default whitespace rule would consume indentation before "^" matches
  space_handling = false,
  patterns = patterns,
  symbols = {}
}
