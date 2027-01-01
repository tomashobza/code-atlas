(package_header (identifier) @package)
(import_header) @import
(class_declaration (type_identifier) @class)
(object_declaration (type_identifier) @class)
(function_declaration (simple_identifier) @function)
(type_alias (type_identifier) @type)
(parameter (simple_identifier) @binding)
(property_declaration (variable_declaration (simple_identifier) @binding))
(call_expression) @call
