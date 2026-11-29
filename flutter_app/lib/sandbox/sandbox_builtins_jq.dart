part of 'sandbox_builtins.dart';

extension SandboxBuiltinsJq on SandboxBuiltins {
  /// Runs the `yq` builtin: like [jq] but parses YAML input into JSON first.
  Future<SandboxBuiltinResult> yq(List<String> args, {String? stdin}) {
    return _jsonFilter(
      'yq',
      args,
      stdin: stdin,
      parse: (content) {
        try {
          return (value: _yamlToJson(yaml.loadYaml(content)), error: null);
        } on yaml.YamlException catch (e) {
          return (value: null, error: 'yq: parse error: $e\n');
        }
      },
    );
  }

  dynamic _yamlToJson(dynamic value) {
    if (value is yaml.YamlMap) {
      return {
        for (final entry in value.entries)
          entry.key.toString(): _yamlToJson(entry.value),
      };
    }
    if (value is yaml.YamlList) {
      return value.map(_yamlToJson).toList();
    }
    return value;
  }
}
