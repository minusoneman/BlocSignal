import 'package:analysis_server_plugin/plugin.dart';
import 'package:analysis_server_plugin/registry.dart';
import 'package:bloc_signals_lint/bloc_signals_lint.dart';

/// Native Dart Analysis Server plugin entrypoint discovered via `plugins:` in
/// `analysis_options.yaml`.
final plugin = BlocSignalsPlugin();

/// Native `analysis_server_plugin` implementation for `bloc_signals_lint`.
class BlocSignalsPlugin extends Plugin {
  @override
  String get name => 'bloc_signals_lint';

  @override
  void register(PluginRegistry registry) {
    final rules = createPlugin().getLintRules(CustomLintConfigs.empty);
    for (final rule in rules) {
      if (rule is DartLintRule) {
        registry.registerWarningRule(BlocAnalysisRule(rule));
        for (final fix in rule.getFixes()) {
          if (fix is DartFix) {
            registry.registerFixForRule(
              rule.code,
              ({required context}) => BlocCorrectionProducer(
                context: context,
                fix: fix,
              ),
            );
          }
        }
      }
    }
  }
}
