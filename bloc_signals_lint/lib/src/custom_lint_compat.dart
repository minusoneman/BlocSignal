// Ignore deprecated_member_use across analyzer 10.x through 14.x.
// ignore_for_file: deprecated_member_use

import 'dart:async';

import 'package:analysis_server_plugin/edit/dart/correction_producer.dart';
import 'package:analysis_server_plugin/edit/dart/dart_fix_kind_priority.dart';
import 'package:analyzer/analysis_rule/analysis_rule.dart';
import 'package:analyzer/analysis_rule/rule_context.dart';
import 'package:analyzer/analysis_rule/rule_visitor_registry.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/token.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:analyzer/dart/element/element.dart';
import 'package:analyzer/dart/element/type.dart';
import 'package:analyzer/diagnostic/diagnostic.dart';
import 'package:analyzer/error/error.dart' as analyzer_error;
import 'package:analyzer/error/listener.dart';
import 'package:analyzer/source/source_range.dart';
import 'package:analyzer_plugin/utilities/change_builder/change_builder_core.dart'
    as plugin_change;
import 'package:analyzer_plugin/utilities/change_builder/change_builder_dart.dart';
import 'package:analyzer_plugin/utilities/fixes/fixes.dart';
import 'package:meta/meta.dart';

/// Legacy alias for `DiagnosticCode` used by custom lint test harnesses.
typedef ErrorCode = analyzer_error.DiagnosticCode;

/// Diagnostic code representing a `bloc_signals_lint` rule.
class LintCode extends analyzer_error.LintCode {
  /// Creates a [LintCode] with `DiagnosticSeverity.WARNING` by default.
  const LintCode({
    required String name,
    required String problemMessage,
    super.correctionMessage,
    super.uniqueName,
    super.severity = analyzer_error.DiagnosticSeverity.WARNING,
  }) : super(name, problemMessage);

  @override
  String get name => lowerCaseName;
}

/// Compatibility extensions for `ClassDeclaration` on `analyzer >= 11.0.0`.
extension BlocClassDeclarationCompat on ClassDeclaration {
  /// The class identifier token.
  Token get name => namePart.typeName;

  /// The members inside the class body.
  NodeList<ClassMember> get members => (body as BlockClassBody).members;

  /// The opening `{` token of the class body.
  Token get leftBracket => (body as BlockClassBody).leftBracket;
}

/// Compatibility extensions for `ConstructorDeclaration` on `analyzer >= 11.0`.
extension BlocConstructorDeclarationCompat on ConstructorDeclaration {
  /// The constructor type identifier node (or the declaration itself).
  AstNode get returnType => typeName ?? this;
}

/// Compatibility extensions for `MixinDeclaration` on `analyzer >= 11.0.0`.
extension BlocMixinDeclarationCompat on MixinDeclaration {
  /// The members inside the mixin body.
  NodeList<ClassMember> get members => (body as BlockClassBody).members;
}

/// Compatibility extensions for `VariableDeclaration` on `analyzer >= 11.0.0`.
extension BlocVariableDeclarationCompat on VariableDeclaration {
  /// The resolved element for this variable declaration.
  VariableElement? get declaredElement => declaredFragment?.element;
}

/// Compatibility extensions for `AnalysisError` on `analyzer >= 11.0.0`.
extension BlocAnalysisErrorCompat on analyzer_error.AnalysisError {
  /// The source range spanned by this diagnostic.
  SourceRange get sourceRange => SourceRange(offset, length);
}

/// Static type checker matching Dart elements and types by name and package.
@immutable
class TypeChecker {
  /// Creates a [TypeChecker] matching [name] in [packageName].
  const TypeChecker.fromName(
    this.name, {
    this.packageName,
  });

  /// The simple declaration name of the type (for example `'BlocSignalBase'`).
  final String name;

  /// Optional package name where the type is declared (for example
  /// `'bloc_signals'`).
  final String? packageName;

  /// Returns `true` if [element] is the exact declaration matched by this
  /// checker.
  bool isExactly(Element element) {
    if (element.name != name) return false;
    final pkg = packageName;
    if (pkg == null) return true;

    final targetUri = element.library?.uri;
    if (targetUri == null) return false;
    if (pkg == targetUri.toString()) return true;

    final firstSegment = targetUri.pathSegments.firstOrNull;
    return firstSegment != null && firstSegment == pkg;
  }

  /// Returns `true` if [staticType] has an element matching [isExactly].
  bool isExactlyType(DartType staticType) {
    final element = staticType.element;
    return element != null && isExactly(element);
  }

  /// Returns `true` if [element] or any of its supertypes matches [isExactly].
  bool isAssignableFrom(Element element) =>
      isExactly(element) ||
      (element is InterfaceElement &&
          element.allSupertypes.any(isExactlyType));

  /// Returns `true` if [staticType] can be assigned to the checked type.
  bool isAssignableFromType(DartType staticType) {
    final element = staticType.element;
    return element != null && isAssignableFrom(element);
  }

  /// Returns `true` if this type is a supertype of [element].
  bool isSuperOf(Element element) {
    if (element is InterfaceElement) {
      var theSuper = element.supertype;
      while (theSuper != null) {
        if (isExactlyType(theSuper)) {
          return true;
        }
        theSuper = theSuper.superclass;
      }
      return element.allSupertypes.any(isExactlyType);
    }
    return false;
  }

  /// Returns `true` if this type is a supertype of [staticType].
  bool isSuperTypeOf(DartType staticType) {
    final element = staticType.element;
    return element != null && isSuperOf(element);
  }

  @override
  bool operator ==(Object other) =>
      other is TypeChecker &&
      other.name == name &&
      other.packageName == packageName;

  @override
  int get hashCode => Object.hash(runtimeType, name, packageName);
}

/// Resolver providing file context for a lint or fix invocation.
abstract class CustomLintResolver {
  /// The file path being analyzed.
  String get path;
}

/// Registry of AST node callbacks for a lint rule or quick-fix.
abstract class LintRuleNodeRegistry {
  /// Registers a callback for [ClassDeclaration] nodes.
  void addClassDeclaration(void Function(ClassDeclaration node) listener);

  /// Registers a callback for [MixinDeclaration] nodes.
  void addMixinDeclaration(void Function(MixinDeclaration node) listener);

  /// Registers a callback for [MethodDeclaration] nodes.
  void addMethodDeclaration(void Function(MethodDeclaration node) listener);

  /// Registers a callback for [MethodInvocation] nodes.
  void addMethodInvocation(void Function(MethodInvocation node) listener);

  /// Registers a callback for [InstanceCreationExpression] nodes.
  void addInstanceCreationExpression(
    void Function(InstanceCreationExpression node) listener,
  );

  /// Registers a callback for [TopLevelVariableDeclaration] nodes.
  void addTopLevelVariableDeclaration(
    void Function(TopLevelVariableDeclaration node) listener,
  );

  /// Registers a callback for [FieldDeclaration] nodes.
  void addFieldDeclaration(void Function(FieldDeclaration node) listener);

  /// Registers a callback for [ExpressionStatement] nodes.
  void addExpressionStatement(void Function(ExpressionStatement node) listener);

  /// Registers a callback for [SuperConstructorInvocation] nodes.
  void addSuperConstructorInvocation(
    void Function(SuperConstructorInvocation node) listener,
  );

  /// Registers a callback for [ConstructorDeclaration] nodes.
  void addConstructorDeclaration(
    void Function(ConstructorDeclaration node) listener,
  );

  /// Registers a callback for [NamedExpression] nodes.
  void addNamedExpression(void Function(NamedExpression node) listener);
}

/// Execution context passed to [DartLintRule.run] and [DartFix.run].
abstract class CustomLintContext {
  /// The AST node callback registry.
  LintRuleNodeRegistry get registry;
}

/// Builder for source file edits in a [DartFix].
abstract class ChangeBuilder {
  /// Schedules a Dart file edit using [buildFileEdit].
  void addDartFileEdit(
    void Function(DartFileEditBuilder builder) buildFileEdit, {
    String? customPath,
  });
}

/// Reporter for creating source changes in a [DartFix].
abstract class ChangeReporter {
  /// Creates a [ChangeBuilder] with the given [message] and [priority].
  ChangeBuilder createChangeBuilder({
    required String message,
    required int priority,
  });
}

/// Base class for quick-fixes associated with a [LintRule].
abstract class Fix {
  /// Creates a [Fix].
  const Fix();
}

/// Base class for Dart AST quick-fixes.
abstract class DartFix extends Fix {
  /// Creates a [DartFix].
  const DartFix();

  /// Registers AST callbacks to compute quick-fix edits for [analysisError].
  void run(
    CustomLintResolver resolver,
    ChangeReporter reporter,
    CustomLintContext context,
    analyzer_error.AnalysisError analysisError,
    List<analyzer_error.AnalysisError> others,
  );
}

/// Base class for lint rules.
abstract class LintRule {
  /// Creates a [LintRule].
  const LintRule();

  /// The diagnostic [LintCode] reported by this rule.
  LintCode get code;

  /// Quick-fixes associated with this lint rule.
  List<Fix> getFixes() => const [];
}

/// Base class for Dart AST lint rules.
abstract class DartLintRule extends LintRule {
  /// Creates a [DartLintRule] with the given [code].
  const DartLintRule({required this.code});

  @override
  final LintCode code;

  /// Registers AST node callbacks on [context] and reports diagnostics via
  /// [reporter].
  void run(
    CustomLintResolver resolver,
    ErrorReporter reporter,
    CustomLintContext context,
  );
}

/// Configuration container for plugin initialization.
class CustomLintConfigs {
  const CustomLintConfigs._();

  /// Empty default configuration.
  static const CustomLintConfigs empty = CustomLintConfigs._();
}

/// Base class for a linter plugin returning a list of [LintRule]s.
abstract class PluginBase {
  /// Creates a [PluginBase].
  const PluginBase();

  /// Returns all lint rules registered by this plugin.
  List<LintRule> getLintRules(CustomLintConfigs configs);
}

/// Adapter bridging a [DartLintRule] to a native `analyzer` [AnalysisRule].
class BlocAnalysisRule extends AnalysisRule {
  /// Creates a [BlocAnalysisRule] wrapping [dartRule].
  BlocAnalysisRule(this.dartRule)
      : super(
          name: dartRule.code.name,
          description: dartRule.code.problemMessage,
        );

  /// The underlying [DartLintRule].
  final DartLintRule dartRule;

  @override
  analyzer_error.DiagnosticCode get diagnosticCode => dartRule.code;

  @override
  void registerNodeProcessors(
    RuleVisitorRegistry registry,
    RuleContext context,
  ) {
    final nodeRegistry = _AnalyzerRuleNodeRegistry(this, registry);
    final customContext = _AnalyzerCustomLintContext(nodeRegistry);
    final resolver = _AnalyzerCustomLintResolver(context);
    final reporter = _AnalyzerRuleErrorReporter(this);
    dartRule.run(resolver, reporter, customContext);
  }
}

class _AnalyzerCustomLintResolver implements CustomLintResolver {
  _AnalyzerCustomLintResolver(this._context);

  final RuleContext _context;

  @override
  String get path => _context.definingUnit.file.path;
}

class _AnalyzerCustomLintContext implements CustomLintContext {
  _AnalyzerCustomLintContext(this.registry);

  @override
  final LintRuleNodeRegistry registry;
}

class _AnalyzerRuleErrorReporter implements ErrorReporter {
  _AnalyzerRuleErrorReporter(this._rule);

  final BlocAnalysisRule _rule;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    final name = invocation.memberName;
    if (name == #atNode) {
      final node = invocation.positionalArguments[0] as AstNode;
      final args = invocation.namedArguments[#arguments] as List<Object>?;
      return _rule.reportAtNode(node, arguments: args ?? const []);
    }
    if (name == #atToken) {
      final token = invocation.positionalArguments[0] as Token;
      final args = invocation.namedArguments[#arguments] as List<Object>?;
      return _rule.reportAtToken(token, arguments: args ?? const []);
    }
    return super.noSuchMethod(invocation);
  }
}

class _AnalyzerRuleNodeRegistry implements LintRuleNodeRegistry {
  _AnalyzerRuleNodeRegistry(this._rule, this._registry);

  final AbstractAnalysisRule _rule;
  final RuleVisitorRegistry _registry;

  @override
  void addClassDeclaration(void Function(ClassDeclaration node) listener) {
    _registry.addClassDeclaration(_rule, _CallbackVisitor(onClass: listener));
  }

  @override
  void addMixinDeclaration(void Function(MixinDeclaration node) listener) {
    _registry.addMixinDeclaration(_rule, _CallbackVisitor(onMixin: listener));
  }

  @override
  void addMethodDeclaration(void Function(MethodDeclaration node) listener) {
    _registry.addMethodDeclaration(_rule, _CallbackVisitor(onMethod: listener));
  }

  @override
  void addMethodInvocation(void Function(MethodInvocation node) listener) {
    _registry.addMethodInvocation(
      _rule,
      _CallbackVisitor(onMethodInvocation: listener),
    );
  }

  @override
  void addInstanceCreationExpression(
    void Function(InstanceCreationExpression node) listener,
  ) {
    _registry.addInstanceCreationExpression(
      _rule,
      _CallbackVisitor(onInstanceCreation: listener),
    );
  }

  @override
  void addTopLevelVariableDeclaration(
    void Function(TopLevelVariableDeclaration node) listener,
  ) {
    _registry.addTopLevelVariableDeclaration(
      _rule,
      _CallbackVisitor(onTopLevelVariable: listener),
    );
  }

  @override
  void addFieldDeclaration(void Function(FieldDeclaration node) listener) {
    _registry.addFieldDeclaration(_rule, _CallbackVisitor(onField: listener));
  }

  @override
  void addExpressionStatement(
    void Function(ExpressionStatement node) listener,
  ) {
    _registry.addExpressionStatement(
      _rule,
      _CallbackVisitor(onExpressionStatement: listener),
    );
  }

  @override
  void addSuperConstructorInvocation(
    void Function(SuperConstructorInvocation node) listener,
  ) {
    _registry.addSuperConstructorInvocation(
      _rule,
      _CallbackVisitor(onSuperConstructor: listener),
    );
  }

  @override
  void addConstructorDeclaration(
    void Function(ConstructorDeclaration node) listener,
  ) {
    _registry.addConstructorDeclaration(
      _rule,
      _CallbackVisitor(onConstructor: listener),
    );
  }

  @override
  void addNamedExpression(void Function(NamedExpression node) listener) {
    _registry.addNamedExpression(
      _rule,
      _CallbackVisitor(onNamedExpression: listener),
    );
  }
}

class _CallbackVisitor extends SimpleAstVisitor<void> {
  _CallbackVisitor({
    this.onClass,
    this.onMixin,
    this.onMethod,
    this.onMethodInvocation,
    this.onInstanceCreation,
    this.onTopLevelVariable,
    this.onField,
    this.onExpressionStatement,
    this.onSuperConstructor,
    this.onConstructor,
    this.onNamedExpression,
  });

  final void Function(ClassDeclaration)? onClass;
  final void Function(MixinDeclaration)? onMixin;
  final void Function(MethodDeclaration)? onMethod;
  final void Function(MethodInvocation)? onMethodInvocation;
  final void Function(InstanceCreationExpression)? onInstanceCreation;
  final void Function(TopLevelVariableDeclaration)? onTopLevelVariable;
  final void Function(FieldDeclaration)? onField;
  final void Function(ExpressionStatement)? onExpressionStatement;
  final void Function(SuperConstructorInvocation)? onSuperConstructor;
  final void Function(ConstructorDeclaration)? onConstructor;
  final void Function(NamedExpression)? onNamedExpression;

  @override
  void visitClassDeclaration(ClassDeclaration node) => onClass?.call(node);

  @override
  void visitMixinDeclaration(MixinDeclaration node) => onMixin?.call(node);

  @override
  void visitMethodDeclaration(MethodDeclaration node) => onMethod?.call(node);

  @override
  void visitMethodInvocation(MethodInvocation node) =>
      onMethodInvocation?.call(node);

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) =>
      onInstanceCreation?.call(node);

  @override
  void visitTopLevelVariableDeclaration(TopLevelVariableDeclaration node) =>
      onTopLevelVariable?.call(node);

  @override
  void visitFieldDeclaration(FieldDeclaration node) => onField?.call(node);

  @override
  void visitExpressionStatement(ExpressionStatement node) =>
      onExpressionStatement?.call(node);

  @override
  void visitSuperConstructorInvocation(SuperConstructorInvocation node) =>
      onSuperConstructor?.call(node);

  @override
  void visitConstructorDeclaration(ConstructorDeclaration node) =>
      onConstructor?.call(node);

  @override
  void visitNamedExpression(NamedExpression node) =>
      onNamedExpression?.call(node);
}

/// Adapter bridging a [DartFix] to a native `analysis_server_plugin`
/// [ResolvedCorrectionProducer].
class BlocCorrectionProducer extends ResolvedCorrectionProducer {
  /// Creates a [BlocCorrectionProducer] wrapping [fix].
  BlocCorrectionProducer({
    required super.context,
    required this.fix,
  });

  /// The underlying [DartFix].
  final DartFix fix;

  String? _computedMessage;

  static const _fixKind = FixKind(
    'bloc_signals.fix.auto',
    DartFixKindPriority.standard,
    '{0}',
  );

  @override
  FixKind get fixKind => _fixKind;

  @override
  List<String>? get fixArguments =>
      [_computedMessage ?? 'Apply BlocSignal quick-fix'];

  @override
  CorrectionApplicability get applicability =>
      CorrectionApplicability.singleLocation;

  @override
  Future<void> compute(plugin_change.ChangeBuilder builder) async {
    final diag = diagnostic;
    final offset = diagnosticOffset;
    final length = diagnosticLength;
    if (diag == null || offset == null || length == null) return;

    final registry = _FixDispatchRegistry();
    final customContext = _AnalyzerCustomLintContext(registry);
    final resolver = _FixResolver(file);
    final reporter = _FixChangeReporter((message) {
      _computedMessage = message;
    });
    final error = _DiagnosticAnalysisErrorAdapter(
      diag,
      SourceRange(offset, length),
    );

    fix.run(resolver, reporter, customContext, error, const []);
    unit.accept(_FixDispatchVisitor(registry));

    for (final pendingEdit in reporter.pendingEdits) {
      await builder.addDartFileEdit(
        pendingEdit.customPath ?? file,
        pendingEdit.buildFileEdit,
      );
    }
  }
}

class _FixResolver implements CustomLintResolver {
  _FixResolver(this.path);

  @override
  final String path;
}

class _PendingDartFileEdit {
  _PendingDartFileEdit({
    required this.buildFileEdit,
    this.customPath,
  });

  final void Function(DartFileEditBuilder builder) buildFileEdit;
  final String? customPath;
}

class _FixChangeReporter implements ChangeReporter {
  _FixChangeReporter(this._onMessage);

  final void Function(String message) _onMessage;
  final List<_PendingDartFileEdit> pendingEdits = [];

  @override
  ChangeBuilder createChangeBuilder({
    required String message,
    required int priority,
  }) {
    _onMessage(message);
    return _FixChangeBuilder(pendingEdits);
  }
}

class _FixChangeBuilder implements ChangeBuilder {
  _FixChangeBuilder(this._pendingEdits);

  final List<_PendingDartFileEdit> _pendingEdits;

  @override
  void addDartFileEdit(
    void Function(DartFileEditBuilder builder) buildFileEdit, {
    String? customPath,
  }) {
    _pendingEdits.add(
      _PendingDartFileEdit(
        buildFileEdit: buildFileEdit,
        customPath: customPath,
      ),
    );
  }
}

class _DiagnosticAnalysisErrorAdapter implements analyzer_error.AnalysisError {
  _DiagnosticAnalysisErrorAdapter(this._diagnostic, this.sourceRange);

  final Diagnostic _diagnostic;

  final SourceRange sourceRange;

  @override
  int get offset => sourceRange.offset;

  @override
  int get length => sourceRange.length;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      _diagnostic.noSuchMethod(invocation);
}

class _FixDispatchRegistry implements LintRuleNodeRegistry {
  final List<void Function(ClassDeclaration)> classDeclarations = [];
  final List<void Function(MixinDeclaration)> mixinDeclarations = [];
  final List<void Function(MethodDeclaration)> methodDeclarations = [];
  final List<void Function(MethodInvocation)> methodInvocations = [];
  final List<void Function(InstanceCreationExpression)>
      instanceCreationExpressions = [];
  final List<void Function(TopLevelVariableDeclaration)>
      topLevelVariableDeclarations = [];
  final List<void Function(FieldDeclaration)> fieldDeclarations = [];
  final List<void Function(ExpressionStatement)> expressionStatements = [];
  final List<void Function(SuperConstructorInvocation)>
      superConstructorInvocations = [];
  final List<void Function(ConstructorDeclaration)> constructorDeclarations =
      [];
  final List<void Function(NamedExpression)> namedExpressions = [];

  @override
  void addClassDeclaration(void Function(ClassDeclaration node) listener) =>
      classDeclarations.add(listener);

  @override
  void addMixinDeclaration(void Function(MixinDeclaration node) listener) =>
      mixinDeclarations.add(listener);

  @override
  void addMethodDeclaration(void Function(MethodDeclaration node) listener) =>
      methodDeclarations.add(listener);

  @override
  void addMethodInvocation(void Function(MethodInvocation node) listener) =>
      methodInvocations.add(listener);

  @override
  void addInstanceCreationExpression(
    void Function(InstanceCreationExpression node) listener,
  ) =>
      instanceCreationExpressions.add(listener);

  @override
  void addTopLevelVariableDeclaration(
    void Function(TopLevelVariableDeclaration node) listener,
  ) =>
      topLevelVariableDeclarations.add(listener);

  @override
  void addFieldDeclaration(void Function(FieldDeclaration node) listener) =>
      fieldDeclarations.add(listener);

  @override
  void addExpressionStatement(
    void Function(ExpressionStatement node) listener,
  ) =>
      expressionStatements.add(listener);

  @override
  void addSuperConstructorInvocation(
    void Function(SuperConstructorInvocation node) listener,
  ) =>
      superConstructorInvocations.add(listener);

  @override
  void addConstructorDeclaration(
    void Function(ConstructorDeclaration node) listener,
  ) =>
      constructorDeclarations.add(listener);

  @override
  void addNamedExpression(void Function(NamedExpression node) listener) =>
      namedExpressions.add(listener);
}

class _FixDispatchVisitor extends RecursiveAstVisitor<void> {
  _FixDispatchVisitor(this._registry);

  final _FixDispatchRegistry _registry;

  @override
  void visitClassDeclaration(ClassDeclaration node) {
    for (final cb in _registry.classDeclarations) {
      cb(node);
    }
    super.visitClassDeclaration(node);
  }

  @override
  void visitMixinDeclaration(MixinDeclaration node) {
    for (final cb in _registry.mixinDeclarations) {
      cb(node);
    }
    super.visitMixinDeclaration(node);
  }

  @override
  void visitMethodDeclaration(MethodDeclaration node) {
    for (final cb in _registry.methodDeclarations) {
      cb(node);
    }
    super.visitMethodDeclaration(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    for (final cb in _registry.methodInvocations) {
      cb(node);
    }
    super.visitMethodInvocation(node);
  }

  @override
  void visitInstanceCreationExpression(InstanceCreationExpression node) {
    for (final cb in _registry.instanceCreationExpressions) {
      cb(node);
    }
    super.visitInstanceCreationExpression(node);
  }

  @override
  void visitTopLevelVariableDeclaration(TopLevelVariableDeclaration node) {
    for (final cb in _registry.topLevelVariableDeclarations) {
      cb(node);
    }
    super.visitTopLevelVariableDeclaration(node);
  }

  @override
  void visitFieldDeclaration(FieldDeclaration node) {
    for (final cb in _registry.fieldDeclarations) {
      cb(node);
    }
    super.visitFieldDeclaration(node);
  }

  @override
  void visitExpressionStatement(ExpressionStatement node) {
    for (final cb in _registry.expressionStatements) {
      cb(node);
    }
    super.visitExpressionStatement(node);
  }

  @override
  void visitSuperConstructorInvocation(SuperConstructorInvocation node) {
    for (final cb in _registry.superConstructorInvocations) {
      cb(node);
    }
    super.visitSuperConstructorInvocation(node);
  }

  @override
  void visitConstructorDeclaration(ConstructorDeclaration node) {
    for (final cb in _registry.constructorDeclarations) {
      cb(node);
    }
    super.visitConstructorDeclaration(node);
  }

  @override
  void visitNamedExpression(NamedExpression node) {
    for (final cb in _registry.namedExpressions) {
      cb(node);
    }
    super.visitNamedExpression(node);
  }
}
