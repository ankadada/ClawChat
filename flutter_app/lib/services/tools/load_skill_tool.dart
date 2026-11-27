import '../skill_service.dart';
import 'tool_registry.dart';

/// Loads an enabled local SKILL.md workflow on demand.
class LoadSkillTool extends Tool {
  final SkillService _skillService;

  LoadSkillTool({SkillService? skillService})
      : _skillService = skillService ?? SkillService();

  @override
  String get name => 'load_skill';

  @override
  String get description =>
      'Load the full SKILL.md instructions for an enabled local skill by its ID.';

  @override
  Map<String, dynamic> get inputSchema => const {
        'type': 'object',
        'properties': {
          'id': {
            'type': 'string',
            'description': 'Skill ID from the Available Local Skills list',
          },
        },
        'required': ['id'],
        'additionalProperties': false,
      };

  @override
  Future<String> execute(Map<String, dynamic> input) async {
    final id = (input['id'] as String? ?? '').trim();
    if (id.isEmpty) return 'Error: missing required parameter "id".';
    final content = await _skillService.loadSkillContent(id);
    if (content == null) {
      return 'Error: skill "$id" not found or currently disabled.';
    }
    return content;
  }
}
