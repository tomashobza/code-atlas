[(class_declaration name: (identifier) @class)
 (record_declaration name: (identifier) @class)
 (interface_declaration name: (identifier) @interface)
 (annotation_type_declaration name: (identifier) @interface)
 (enum_declaration name: (identifier) @enum)]
[(method_declaration name: (identifier) @method)
 (constructor_declaration name: (identifier) @method)
 (compact_constructor_declaration name: (identifier) @method)
 (annotation_type_element_declaration name: (identifier) @method)]
(method_invocation name: (identifier) @call)
(package_declaration [(identifier) (scoped_identifier)] @package)
(import_declaration (scoped_identifier) @import)
(variable_declarator name: (identifier) @binding)
(formal_parameter name: (identifier) @binding)
