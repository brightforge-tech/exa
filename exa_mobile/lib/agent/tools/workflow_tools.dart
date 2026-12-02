import '../../data/models/api_connection.dart';
import '../../data/repositories/api_connection_repository.dart';
import '../models/agent_ids.dart';
import '../skills/models/workflow_skill.dart';
import '../skills/workflow_skill_repository.dart';
import 'agent_tool.dart';

/// Saved workflows: multi-step procedures the user asks Exa to remember -
/// "when I say 'chase overdue invoices', find invoices more than 30 days
/// overdue in the ERP and send each customer a reminder".
///
/// A workflow is a [WorkflowSkill] the user owns rather than one the app
/// ships, so it inherits everything skills already have: it is matched by
/// its trigger phrases or by "run `name`", its steps go through
/// `ToolRegistry.execute` (so every gate, confirmation and log still
/// applies), its versions are immutable, and it can be put on a schedule by
/// an `agent_task` job whose instructions say to run it.
class WorkflowTools {
  WorkflowTools({
    required this.skills,
    required this.toolExists,
    required this.domainOf,
    this.apiConnections,
  });

  final WorkflowSkillRepository skills;

  /// Whether a tool of that name is registered.
  final bool Function(String toolName) toolExists;

  /// The domain a tool belongs to, so the workflow carries its domains.
  final String? Function(String toolName) domainOf;

  /// When present, API steps are checked against the real connections.
  final ApiConnectionRepository? apiConnections;

  static const maxSteps = 20;

  /// Tools a workflow step may not call: a workflow that writes workflows
  /// is a loop nobody asked for.
  static const _forbiddenStepTools = {
    'create_workflow',
    'delete_workflow',
    'list_workflows',
    'expand_tools',
  };

  static const _apiTools = {
    'query_api': ApiEffect.read,
    'send_api_request': ApiEffect.write,
    'delete_api_record': ApiEffect.delete,
  };

  List<AgentTool> build() => [
        AgentTool(
          name: 'list_workflows',
          description:
              'Lists saved workflows - the multi-step procedures the user '
              'asked you to remember, plus the built-in ones - with their '
              'trigger phrases and steps.',
          permission: 'behaviors.read',
          inputSchema: const {
            'type': 'object',
            'properties': {},
            'required': <String>[],
          },
          execute: (_) => _list(),
        ),
        AgentTool(
          name: 'create_workflow',
          description:
              'Saves a reusable workflow: named, ordered steps that each call '
              'one of your tools, run whenever the user says one of its '
              'trigger phrases or "run <name>". Use it when the user wants a '
              'procedure remembered ("whenever I say close the month, ...", '
              '"make a workflow that turns an accepted quote into an invoice '
              'and sends it"). Saving under an existing name makes a new '
              'version. Mode "guided" (default) gives you the steps as a '
              'recipe and you do them, which suits anything needing judgment '
              'or values from the request ("for customer X"); mode '
              '"deterministic" runs the steps exactly, with no inputs. In '
              'arguments, "{{input.name}}" is a declared input, '
              '"{{step_id.field}}" a field of an earlier step\'s result, and '
              'inside a for_each step "{{item.field}}" the current item. To '
              'run it on a schedule, afterwards create an agent_task job '
              'whose instructions are "Run the <name> workflow", with an '
              'outbound grant for each write operation it needs, e.g. '
              '"send_api_request:erp.send_invoice". The user approves '
              'saving it.',
          permission: 'behaviors.write',
          requiresConfirmation: true,
          inputSchema: const {
            'type': 'object',
            'properties': {
              'name': {
                'type': 'string',
                'description': 'snake_case, e.g. "chase_overdue_invoices". '
                    'The user runs it by saying "run chase overdue invoices".',
              },
              'description': {
                'type': 'string',
                'description': 'What it does and when it is used.',
              },
              'trigger_phrases': {
                'type': 'array',
                'items': {'type': 'string'},
                'description': 'Things the user will say to start it '
                    '("chase overdue invoices", "send payment reminders").',
              },
              'mode': {
                'type': 'string',
                'enum': ['guided', 'deterministic'],
              },
              'inputs': {
                'type': 'object',
                'description': 'Values a guided run takes from the request, '
                    'as name -> description, e.g. {"customer": "customer '
                    'name or id"}.',
              },
              'steps': {
                'type': 'array',
                'items': {
                  'type': 'object',
                  'properties': {
                    'id': {'type': 'string'},
                    'name': {'type': 'string'},
                    'tool': {'type': 'string'},
                    'arguments': {'type': 'object'},
                    'depends_on': {
                      'type': 'array',
                      'items': {'type': 'string'},
                    },
                    'condition': {
                      'type': 'string',
                      'description': 'e.g. "find.result.length > 0"',
                    },
                    'for_each': {
                      'type': 'string',
                      'description':
                          'Path to a list in an earlier result, e.g. '
                              '"find.result.items"; the step runs per item.',
                    },
                    'on_failure': {
                      'type': 'string',
                      'enum': ['stop', 'continue', 'skip', 'retry'],
                    },
                    'optional': {'type': 'boolean'},
                  },
                  'required': ['id', 'name', 'tool'],
                },
              },
            },
            'required': ['name', 'description', 'steps'],
          },
          execute: _create,
        ),
        AgentTool(
          name: 'delete_workflow',
          description:
              'Removes a saved workflow the user created, so its phrases no '
              'longer start it. Built-in workflows cannot be removed.',
          permission: 'behaviors.write',
          requiresConfirmation: true,
          inputSchema: const {
            'type': 'object',
            'properties': {
              'name': {'type': 'string'},
            },
            'required': ['name'],
          },
          execute: _delete,
        ),
      ];

  // --------------------------------------------------------------- list --

  Future<ToolResult> _list() async {
    final latest = await latestVersions(skills);
    return ToolResult.ok({
      'count': latest.length,
      'workflows': [
        for (final skill in latest)
          {
            'name': skill.name,
            'description': skill.description,
            'version': skill.version,
            'mode': skill.mode.wireName,
            'built_in': skill.isSystemSkill,
            'enabled': skill.isEnabled,
            if (skill.triggerExamples.isNotEmpty)
              'trigger_phrases': skill.triggerExamples,
            'steps': skill.describeSteps(),
          },
      ],
    });
  }

  /// The newest version of every workflow, enabled or not, by name.
  static Future<List<WorkflowSkill>> latestVersions(
      WorkflowSkillRepository skills) async {
    final byName = <String, WorkflowSkill>{};
    for (final skill in await skills.listAllVersions()) {
      final seen = byName[skill.name];
      if (seen == null || skill.version > seen.version) {
        byName[skill.name] = skill;
      }
    }
    final list = byName.values.toList()
      ..sort((a, b) => a.isSystemSkill == b.isSystemSkill
          ? a.name.compareTo(b.name)
          : a.isSystemSkill
              ? 1
              : -1);
    return list;
  }

  // ------------------------------------------------------------- create --

  Future<ToolResult> _create(Map<String, Object?> input) async {
    final name = '${input['name'] ?? ''}'.trim().toLowerCase();
    if (!RegExp(r'^[a-z][a-z0-9_]{2,59}$').hasMatch(name)) {
      return const ToolResult.fail(
          'name must be snake_case: lower-case letters, digits and '
          'underscores, starting with a letter (e.g. "chase_overdue_invoices").');
    }
    final description = '${input['description'] ?? ''}'.trim();
    if (description.isEmpty) {
      return const ToolResult.fail('description must not be empty.');
    }

    final versions = [
      for (final skill in await skills.listAllVersions())
        if (skill.name == name) skill,
    ];
    if (versions.any((skill) => skill.isSystemSkill)) {
      return ToolResult.fail(
          '"$name" is a built-in workflow and cannot be replaced. Choose '
          'another name.');
    }

    final mode = SkillExecutionMode.fromWireName(
        '${input['mode'] ?? 'guided'}');
    final rawInputs = input['inputs'];
    final inputs = <String, String>{
      if (rawInputs is Map)
        for (final entry in rawInputs.entries) '${entry.key}': '${entry.value}',
    };
    if (mode == SkillExecutionMode.deterministic && inputs.isNotEmpty) {
      return const ToolResult.fail(
          'A deterministic workflow runs exactly as saved and cannot take '
          'inputs from the request. Use mode "guided", or remove the inputs '
          'and put fixed values in the arguments.');
    }

    final rawSteps = input['steps'];
    if (rawSteps is! List || rawSteps.isEmpty) {
      return const ToolResult.fail('A workflow needs at least one step.');
    }
    if (rawSteps.length > maxSteps) {
      return const ToolResult.fail(
          'A workflow may have at most $maxSteps steps.');
    }

    final steps = <SkillStep>[];
    final ids = <String>{};
    final domains = <String>{};
    for (var i = 0; i < rawSteps.length; i++) {
      final raw = rawSteps[i];
      if (raw is! Map) {
        return ToolResult.fail('Step ${i + 1} must be an object.');
      }
      final error = await _checkStep(raw, i, ids, inputs, mode);
      if (error != null) return ToolResult.fail(error);
      final id = '${raw['id']}'.trim();
      final tool = '${raw['tool']}'.trim();
      ids.add(id);
      final domain = domainOf(tool);
      if (domain != null) domains.add(domain);
      steps.add(SkillStep(
        id: id,
        name: '${raw['name']}'.trim(),
        toolName: tool,
        argumentTemplate: raw['arguments'] is Map
            ? (raw['arguments'] as Map).cast<String, dynamic>()
            : const {},
        dependsOn: (raw['depends_on'] as List?)
                ?.map((d) => '$d'.trim())
                .toList() ??
            const [],
        condition: _optionalText(raw['condition']),
        forEachPath: _optionalText(raw['for_each']),
        failurePolicy: switch ('${raw['on_failure'] ?? 'stop'}') {
          'continue' => SkillStepFailurePolicy.continueAndReport,
          'skip' => SkillStepFailurePolicy.skip,
          'retry' => SkillStepFailurePolicy.retry,
          _ => SkillStepFailurePolicy.stop,
        },
        maxRetries: raw['on_failure'] == 'retry' ? 2 : 0,
        isOptional: raw['optional'] == true,
      ));
    }

    final triggers = <String>[
      for (final phrase in (input['trigger_phrases'] as List?) ?? const [])
        if ('$phrase'.trim().length >= 4) '$phrase'.trim(),
    ].take(10).toList();

    final version = versions.isEmpty
        ? 1
        : versions.map((s) => s.version).reduce((a, b) => a > b ? a : b) + 1;
    final now = DateTime.now();
    final skill = WorkflowSkill(
      id: AgentId.skill(),
      name: name,
      description: description,
      version: version,
      mode: mode,
      requiredDomains: domains,
      requiredOutputs: const {},
      triggerExamples: triggers,
      inputSchema: {
        if (inputs.isNotEmpty)
          'properties': {
            for (final entry in inputs.entries)
              entry.key: {'type': 'string', 'description': entry.value},
          },
      },
      steps: steps,
      isSystemSkill: false,
      createdAt: now,
      updatedAt: now,
    );
    await skills.insert(skill);
    return ToolResult.ok({
      'id': skill.id,
      'name': name,
      'version': version,
      'mode': mode.wireName,
      'steps': skill.describeSteps(),
      'starts_with': [
        'run ${name.replaceAll('_', ' ')}',
        ...triggers,
      ],
      'note': 'Saved. It is listed in Settings > Workflows. To run it on a '
          'schedule, create an agent_task job with instructions "Run the '
          '${name.replaceAll('_', ' ')} workflow".',
    });
  }

  /// Returns an error the model can fix from, or null.
  Future<String?> _checkStep(
    Map<dynamic, dynamic> raw,
    int index,
    Set<String> earlierIds,
    Map<String, String> inputs,
    SkillExecutionMode mode,
  ) async {
    final label = 'Step ${index + 1}';
    final id = '${raw['id'] ?? ''}'.trim();
    if (!RegExp(r'^[a-z][a-z0-9_]{0,39}$').hasMatch(id)) {
      return '$label: id must be a short snake_case word (e.g. "find").';
    }
    if (earlierIds.contains(id) || id == 'input' || id == 'item') {
      return '$label: id "$id" is already used or reserved.';
    }
    if ('${raw['name'] ?? ''}'.trim().isEmpty) {
      return '$label: name must not be empty.';
    }
    final tool = '${raw['tool'] ?? ''}'.trim();
    if (!toolExists(tool)) return '$label: there is no tool "$tool".';
    if (_forbiddenStepTools.contains(tool)) {
      return '$label: a workflow step cannot call $tool.';
    }
    final arguments = raw['arguments'];
    if (arguments != null && arguments is! Map) {
      return '$label: arguments must be an object.';
    }
    for (final dep in (raw['depends_on'] as List?) ?? const []) {
      if (!earlierIds.contains('$dep'.trim())) {
        return '$label depends on "$dep", which is not an earlier step.';
      }
    }

    // Every placeholder must point at something that will exist when the
    // step runs. An unresolvable one becomes an empty value at run time -
    // a step that silently does the wrong thing.
    final forEach = _optionalText(raw['for_each']);
    final references = <String>[
      ..._placeholders(arguments),
      ?forEach,
      ?_conditionRoot(_optionalText(raw['condition'])),
    ];
    for (final reference in references) {
      if (reference.isEmpty) continue;
      final root = reference.split('.').first;
      if (root == 'item') {
        if (forEach == null) {
          return '$label uses {{$reference}} but has no for_each.';
        }
        continue;
      }
      if (root == 'input') {
        final field = reference.split('.').skip(1).firstOrNull;
        if (mode == SkillExecutionMode.deterministic) {
          return '$label uses {{$reference}}, but a deterministic workflow '
              'has no inputs.';
        }
        if (field != null && !inputs.containsKey(field)) {
          return '$label uses {{$reference}}; declare "$field" in inputs.';
        }
        continue;
      }
      if (!earlierIds.contains(root)) {
        return '$label refers to "$root", which is not an earlier step '
            '(or "input" / "item").';
      }
    }

    // An API step always names its target, guided or not: it is what the
    // step means to the reader, and what a schedule's grant is narrowed to.
    final effect = _apiTools[tool];
    if (effect != null && arguments is! Map) {
      return '$label: $tool steps must name a connection and operation in '
          'arguments.';
    }
    final connections = apiConnections;
    if (effect != null && connections != null && arguments is Map) {
      final connectionName = '${arguments['connection'] ?? ''}'.trim();
      final operationName = '${arguments['operation'] ?? ''}'.trim();
      if (connectionName.isEmpty ||
          operationName.isEmpty ||
          connectionName.contains('{{') ||
          operationName.contains('{{')) {
        return '$label: $tool steps must name a fixed connection and '
            'operation in arguments.';
      }
      final connection = await connections.getConnectionByName(connectionName);
      if (connection == null) {
        return '$label: there is no connected system "$connectionName".';
      }
      final operation =
          await connections.getOperation(connection.id, operationName);
      if (operation == null) {
        return '$label: ${connection.title} has no operation '
            '"$operationName" (see list_api_operations).';
      }
      if (operation.effect != effect) {
        return '$label: "$operationName" is a ${operation.effect.wireName} '
            'operation; use ${operation.effect.toolName}.';
      }
    }
    return null;
  }

  static Iterable<String> _placeholders(Object? value) sync* {
    if (value is String) {
      for (final match in RegExp(r'\{\{([^}]+)\}\}').allMatches(value)) {
        yield match.group(1)!.trim();
      }
    } else if (value is Map) {
      for (final inner in value.values) {
        yield* _placeholders(inner);
      }
    } else if (value is List) {
      for (final inner in value) {
        yield* _placeholders(inner);
      }
    }
  }

  /// The path a condition reads (`find.result.length > 0` ->
  /// `find.result.length`), or null.
  static String? _conditionRoot(String? condition) => condition == null
      ? null
      : RegExp(r'^\s*([A-Za-z_][\w.]*)').firstMatch(condition)?.group(1);

  static String? _optionalText(Object? value) {
    final text = value is String ? value.trim() : '';
    return text.isEmpty ? null : text;
  }

  // ------------------------------------------------------------- delete --

  Future<ToolResult> _delete(Map<String, Object?> input) async {
    final name = '${input['name'] ?? ''}'.trim().toLowerCase();
    final versions = [
      for (final skill in await skills.listAllVersions())
        if (skill.name == name) skill,
    ];
    if (versions.isEmpty) {
      return ToolResult.fail('There is no workflow named "$name".');
    }
    if (versions.any((skill) => skill.isSystemSkill)) {
      return ToolResult.fail(
          '"$name" is built in and cannot be removed. The user can switch it '
          'off in Settings > Workflows.');
    }
    // Disabled, not deleted: past runs name these versions, and a version
    // referenced by history stays readable.
    for (final skill in versions) {
      if (skill.isEnabled) await skills.setEnabled(skill.id, false);
    }
    return ToolResult.ok({'name': name, 'removed': true});
  }
}
