part of 'preferences_service.dart';

extension PreferencesServiceAgentMode on PreferencesService {
  static const String _keyAgentMode = 'agent_mode';

  AgentMode get agentMode {
    if (!_initialized) return AgentMode.action;
    final raw = _prefs.getString(_keyAgentMode);
    return raw == 'plan' ? AgentMode.plan : AgentMode.action;
  }

  set agentMode(AgentMode mode) {
    if (!_initialized) return;
    _prefs.setString(
      _keyAgentMode,
      mode == AgentMode.plan ? 'plan' : 'action',
    );
  }
}
