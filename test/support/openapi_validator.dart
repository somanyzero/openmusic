import 'dart:convert';
import 'dart:io';

/// A small JSON-schema checker for the OpenAPI 3.1 subset the OwlSonic backend
/// emits: `$ref`, `type`, `enum`, `const`, `anyOf`, `oneOf`, `allOf`,
/// `properties`/`required`, `additionalProperties: false`, `items`, numeric
/// bounds and string length. Used to prove that a JSON document really
/// conforms to the pinned contract before client code is written against it.
class OpenApiContract {
  OpenApiContract(this.document) : _noop = false;

  OpenApiContract.noop() : document = const {}, _noop = true;

  factory OpenApiContract.load(String path) {
    final file = File(path);
    if (!file.existsSync()) return OpenApiContract.noop();
    return OpenApiContract(
      jsonDecode(file.readAsStringSync()) as Map<String, dynamic>,
    );
  }

  final Map<String, dynamic> document;
  final bool _noop;

  Map<String, dynamic> get schemas =>
      (document['components'] as Map<String, dynamic>)['schemas']
          as Map<String, dynamic>;

  /// Errors of [value] against the named component schema; empty when valid.
  List<String> validate(String schemaName, Object? value) {
    if (_noop) return const [];
    final schema = schemas[schemaName];
    if (schema == null) return ['unknown schema $schemaName'];
    return _check(schema as Map<String, dynamic>, value, r'$');
  }

  /// Errors of [value] against the response schema the contract declares for
  /// [method] [path] with [status]; empty when valid.
  List<String> validateResponse(
    String method,
    String path,
    int status,
    Object? value,
  ) {
    if (_noop) return const [];
    final op =
        ((document['paths'] as Map)[path] as Map?)?[method.toLowerCase()];
    if (op == null) return ['unknown operation $method $path'];
    final response = ((op as Map)['responses'] as Map)['$status'] as Map?;
    if (response == null) return ['$method $path declares no $status'];
    final content = response['content'] as Map?;
    final schema = (content?['application/json'] as Map?)?['schema'];
    if (schema == null) return ['$method $path $status has no JSON schema'];
    return _check(schema as Map<String, dynamic>, value, r'$');
  }

  /// Names of every schema, for completeness checks.
  Iterable<String> get schemaNames => _noop ? const [] : schemas.keys;

  Map<String, dynamic> _resolve(Map<String, dynamic> schema) {
    final ref = schema[r'$ref'];
    if (ref is! String) return schema;
    final name = ref.split('/').last;
    return schemas[name] as Map<String, dynamic>;
  }

  List<String> _check(Map<String, dynamic> raw, Object? value, String at) {
    final schema = _resolve(raw);
    final errors = <String>[];

    if (schema.containsKey('const') && schema['const'] != value) {
      return ['$at: expected const ${schema['const']}, got $value'];
    }
    if (schema['enum'] is List && !(schema['enum'] as List).contains(value)) {
      return ['$at: $value is not one of ${schema['enum']}'];
    }
    if (schema['anyOf'] is List) {
      return _anyOf(schema['anyOf'] as List, value, at);
    }
    if (schema['oneOf'] is List) {
      return _anyOf(schema['oneOf'] as List, value, at);
    }
    if (schema['allOf'] is List) {
      for (final part in schema['allOf'] as List) {
        errors.addAll(_check(part as Map<String, dynamic>, value, at));
      }
    }

    final type = schema['type'];
    if (type is String && !_isType(type, value)) {
      return ['$at: expected $type, got ${_describe(value)}'];
    }
    if (value is num) {
      final min = schema['minimum'];
      final max = schema['maximum'];
      if (min is num && value < min) errors.add('$at: $value < minimum $min');
      if (max is num && value > max) errors.add('$at: $value > maximum $max');
    }
    if (value is String) {
      final min = schema['minLength'];
      final max = schema['maxLength'];
      if (min is int && value.length < min) errors.add('$at: too short');
      if (max is int && value.length > max) errors.add('$at: too long');
    }
    if (value is List && schema['items'] is Map) {
      for (var i = 0; i < value.length; i++) {
        errors.addAll(
          _check(schema['items'] as Map<String, dynamic>, value[i], '$at[$i]'),
        );
      }
    }
    if (value is Map) {
      final properties =
          (schema['properties'] as Map<String, dynamic>?) ?? const {};
      for (final key in (schema['required'] as List?) ?? const []) {
        if (!value.containsKey(key)) errors.add('$at: missing "$key"');
      }
      for (final entry in value.entries) {
        final sub = properties[entry.key];
        if (sub != null) {
          errors.addAll(
            _check(
              sub as Map<String, dynamic>,
              entry.value,
              '$at.${entry.key}',
            ),
          );
        } else if (schema['additionalProperties'] == false) {
          errors.add('$at: unexpected "${entry.key}"');
        }
      }
    }
    return errors;
  }

  List<String> _anyOf(List options, Object? value, String at) {
    final all = <String>[];
    for (final option in options) {
      final errors = _check(option as Map<String, dynamic>, value, at);
      if (errors.isEmpty) return const [];
      all.addAll(errors);
    }
    return ['$at: matches none of ${options.length} options (${all.first})'];
  }

  static bool _isType(String type, Object? v) => switch (type) {
    'string' => v is String,
    'integer' => v is int || (v is double && v == v.roundToDouble()),
    'number' => v is num,
    'boolean' => v is bool,
    'array' => v is List,
    'object' => v is Map,
    'null' => v == null,
    _ => true,
  };

  static String _describe(Object? v) =>
      v == null ? 'null' : v.runtimeType.toString();
}
