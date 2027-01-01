(function_definition name: (word) @function)
(command name: (command_name) @call)
((command name: (command_name) @_source) @import
 (#any-of? @_source "source" "."))
