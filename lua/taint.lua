local M = {}

M.ns = vim.api.nvim_create_namespace("taint")

local taint = {
    assignment = "@taint.assignment",
    scope = "@taint.scope",
    input = "@taint.input",
    output = "@taint.output",
    definition = "@taint.definition",
    symbol = "@taint.symbol",
    virt_text = "@taint.virt_text"
}

local assignment_types = {"assignment_statement", "short_var_declaration"}
local identifier_types = {"identifier", "field_identifier"}

vim.api.nvim_set_hl(M.ns, taint.assignment, {bg = "#204090", default = true})
vim.api.nvim_set_hl(M.ns, taint.scope, {bg = "#102030", default = true})
vim.api.nvim_set_hl(M.ns, taint.input, {bg = "#0050f0", default = true})
vim.api.nvim_set_hl(M.ns, taint.output, {bg = "#700070", default = true})
vim.api.nvim_set_hl(M.ns, taint.definition, {bg = "#905000", default = true})
vim.api.nvim_set_hl(M.ns, taint.symbol, {bg = "#448899", default = true})
vim.api.nvim_set_hl(M.ns, taint.virt_text, {fg = "#306090", default = true})

-- Given a node type, this produces a predicate function that returns true if
-- a given node is that type.
---@param type string
---@return fun(node: TSNode): boolean
---@nodiscard
local function node_is_type(type)
    return function(node)
        return node:type() == type
    end
end

-- Predicate function that returns true if the given node is an identifier.
---@param node TSNode
---@return boolean
---@nodiscard
local function node_is_identifier(node)
    return node_is_type("identifier")(node)
end

-- Helper to extmark a node.
---@param node TSNode
---@param type string
---@param virtual_text string?
---@return integer id
---@see vim.api.nvim_buf_set_extmark
local function extmark(node, type, virtual_text)
    local virt_text = nil
    if virtual_text then
        virt_text = {{virtual_text, taint.virt_text}}
    end

    local start_row, start_col, end_row, end_col = node:range()
    ---@type vim.api.keyset.set_extmark
    local extmark_opts = {
        end_col = end_col,
        end_row = end_row,
        hl_group = type,
        virt_text = virt_text
    }

    return vim.api.nvim_buf_set_extmark(0, M.ns, start_row, start_col, extmark_opts)
end

-- For a given node, get a list of all its child nodes (recursively) that are
-- of a given type.
---@param node TSNode
---@param types string[]
---@param descendants TSNode[]?
---@return TSNode[] descendants
local function descendants_of_types(node, types, descendants)
    descendants = descendants or {}

    for child, _ in node:iter_children() do
        if vim.list_contains(types, child:type()) then
            table.insert(descendants, child)
        else
            descendants_of_types(child, types, descendants)
        end
    end

    return descendants
end

-- Query for scopes and definitions.
---@param root TSNode
---@param language string
---@return Captures
---@nodiscard
local function build_captures(root, language)
    local query = assert(vim.treesitter.query.get(language, "locals"))

    ---@class (exact) Captures
    ---@field scopes TSNode[]
    ---@field definitions TSNode[]
    local captured = {
        scopes = {},
        definitions = {}
    }

    -- For documentation on local queries, see
    -- https://github.com/nvim-treesitter/nvim-treesitter/blob/main/CONTRIBUTING.md#locals,
    -- https://tree-sitter.github.io/tree-sitter/3-syntax-highlighting.html#local-variables.
    for id, node in query:iter_captures(root, 0) do
        local capture = assert(query.captures[id])
        if capture == "local.scope" then
            -- This node introduces a new local scope.
            table.insert(captured.scopes, node)
        elseif vim.startswith(capture, "local.definition") then
            -- This node contains the name of a definition within the local
            -- scope.
            table.insert(captured.definitions, node)
        end
    end

    return captured
end

-- For a given node and list of scopes, find the "smallest" scope containing the
-- node.
---@param node TSNode
---@param scopes TSNode[]
---@return TSNode scope The smallest containing scope
---@nodiscard
local function closest_scope(node, scopes)
    while node do
        if vim.tbl_contains(scopes, node) then
            return node
        end

        -- This assertion is safe, since the root will always be defining a
        -- scope, assuming we included it in the given list of scopes.
        node = assert(node:parent())
    end

    -- We throw here rather than returning the root ("defining errors out of
    -- existence") because we expect to return the root above, in the worst case
    -- scenario, so treat this as an assertion.
    error("Failed to find closest scope")
end

-- Find the scope in the given map that the node is defined in, if it exists.
---@param node TSNode
---@param scope_definitions_map { [string]: TSNode[] }
---@return TSNode? scope, TSNode? definition
---@nodiscard
local function defining_scope(node, scope_definitions_map)
    local text = vim.treesitter.get_node_text(node, 0)

    ---@type TSNode?
    local scope = node
    while scope do
        -- Check if the symbol is a scope by seeing if it's in our map. If so,
        -- we'll iterate over the definitions it contains. If not, we'll select
        -- its parent as a candidate scope and try again.
        local definitions = scope_definitions_map[scope:id()]
        if definitions ~= nil then
            for _, definition in ipairs(definitions) do
                if vim.treesitter.get_node_text(definition, 0) == text then
                    return scope, definition
                end
            end
        end

        scope = scope:parent()
    end

    -- For symbols that aren't defined anywhere, e.g. struct fields or language
    -- builtins like "true", there's nothing sensible to return.
    return nil, nil
end

-- For a given scope node, find all nodes of type in types within it.
---@param node TSNode
---@param types string[]
---@param accumulator TSNode[]?
---@return TSNode[] nodes Nodes whose type is in types
local function node_types_in_scope(node, types, accumulator)
    accumulator = accumulator or {}

    if vim.list_contains(types, node:type()) then
        table.insert(accumulator, node)
    end

    for child in node:iter_children() do
        node_types_in_scope(child, types, accumulator)
    end

    return accumulator
end

-- Recursively mark assignments and inputs affecting the given node.
---@param node TSNode
---@param scope TSNode
---@param definition TSNode
---@param definitions_in_scope_id { [string]: TSNode[] }
---@param visited string[]?
local function assignees_and_inputs(node, scope, definition, definitions_in_scope_id, visited)
    visited = visited or {}

    if vim.list_contains(visited, definition:id()) then
        return
    end
    table.insert(visited, definition:id())

    local node_row, node_col = node:range()

    for _, assignment in ipairs(node_types_in_scope(scope, assignment_types)) do
        local assignment_row, assignment_col = assignment:range()
        if assignment_row <= node_row and not (assignment_row == node_row and assignment_col > node_col) then
            for left_child in (
                vim.iter(
                    assert(assignment:field("left")[1]):named_children()
                ):filter(node_is_identifier) --[[@as fun(): TSNode]]
            ) do
                local _, left_child_definition = defining_scope(left_child, definitions_in_scope_id)
                if left_child_definition and left_child_definition:id() == definition:id() then
                    extmark(left_child, taint.assignment)
                    for right_child in assert(assignment:field("right")[1]):iter_children() do
                        for identifier in (
                            vim.iter(
                                descendants_of_types(right_child, {"identifier"})
                            ):filter(function(x)
                                ---@cast x TSNode
                                return not node:equal(x)
                            end) --[[@as fun(): TSNode]]
                        ) do
                            extmark(identifier, taint.input,
                                    vim.treesitter.get_node_text(node, 0) .. "<-" ..  vim.treesitter.get_node_text(identifier, 0))
                            local child_scope, child_definition = defining_scope(identifier, definitions_in_scope_id)
                            if child_scope ~= nil then
                                assignees_and_inputs(identifier, child_scope, assert(child_definition),
                                                     definitions_in_scope_id, visited)
                            end
                        end
                    end
                    break
                end
            end
        end
    end
end

---@param node TSNode
---@param scope TSNode
---@param definition TSNode
---@param definitions_in_scope_id { [string]: TSNode[] }
---@param visited string[]?
local function assignments_and_outputs(node, scope, definition, definitions_in_scope_id, visited)
    visited = visited or {}

    if vim.list_contains(visited, definition:id()) then
        return
    end
    table.insert(visited, definition:id())

    local node_row, node_col = node:range()

    for _, assignment in ipairs(node_types_in_scope(scope, assignment_types)) do
        local assignment_row, assignment_col = assignment:range()
        if assignment_row > node_row or (assignment_row == node_row and assignment_col > node_col) then
            for right_child in assert(assignment:field("right")[1]):iter_children() do
                for _, identifier in ipairs(descendants_of_types(right_child, identifier_types)) do
                    local _, identifier_definition = defining_scope(identifier, definitions_in_scope_id)
                    if identifier_definition and identifier_definition:id() == definition:id() then
                        extmark(identifier, taint.output)
                        for left_child in (
                            vim.iter(
                                assert(assignment:field("left")[1]):named_children()
                            ):filter(node_is_identifier) --[[@as fun(): TSNode]]
                        ) do
                            extmark(left_child, taint.output,
                                    vim.treesitter.get_node_text(node, 0) .. "->" .. vim.treesitter.get_node_text(left_child, 0))
                            local child_scope, child_definition = defining_scope(left_child, definitions_in_scope_id)
                            if child_scope ~= nil then
                                assignments_and_outputs(left_child, child_scope, assert(child_definition),
                                                        definitions_in_scope_id, visited)
                            end
                        end
                        break
                    end
                end
            end
        end
    end
end

M.clear = function()
    vim.api.nvim_buf_clear_namespace(0, M.ns, 0, -1)
end

M.main = function()
    M.clear()
    vim.api.nvim_win_set_hl_ns(0, M.ns)

    local parser = assert(vim.treesitter.get_parser())
    -- We parse the whole tree first, just in case. See
    -- https://neovim.io/doc/user/treesitter/#vim.treesitter.get_node().
    assert(parser:parse())

    local node = assert(vim.treesitter.get_node())
    local root = node:tree():root()
    local captures = build_captures(root, parser:lang())

    -- A map from a scope ID to definitions it contains.
    ---@type { [string]: TSNode[] }
    local definitions_in_scope_id = {}
    for _, def in ipairs(captures.definitions) do
        local scope_id = closest_scope(def, captures.scopes):id()
        definitions_in_scope_id[scope_id] = definitions_in_scope_id[scope_id] or {}
        table.insert(definitions_in_scope_id[scope_id], def)
    end

    local scope, definition = defining_scope(node, definitions_in_scope_id)
    -- If no scope, it's maybe imported or similar, so just abort.
    if scope == nil then return end
    assert(definition)

    assignees_and_inputs(node, scope, definition, definitions_in_scope_id)
    assignments_and_outputs(node, scope, definition, definitions_in_scope_id)

    extmark(scope, taint.scope)
    extmark(definition, taint.definition, "Definition of " .. vim.treesitter.get_node_text(definition, 0))
    extmark(node, taint.symbol, "Symbol")
end

return M
