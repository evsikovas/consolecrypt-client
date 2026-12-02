part of 'rabbit_admin_panel.dart';

class _AdminForm extends StatefulWidget {
  const _AdminForm({
    required this.resource,
    required this.existing,
    required this.onSave,
    required this.onSaved,
    required this.onCancel,
  });
  final _Resource resource;
  final _Row? existing;
  final Future<void> Function(_Row request, {Uint8List? password}) onSave;
  final VoidCallback onSaved, onCancel;
  @override
  State<_AdminForm> createState() => _AdminFormState();
}

class _AdminFormState extends State<_AdminForm> {
  final fields = <String, TextEditingController>{};
  final errors = <String, String>{};
  late String applyTo;
  Object? failure;
  bool saving = false;
  bool get editing => widget.existing != null;

  @override
  void initState() {
    super.initState();
    final row = widget.existing ?? const <String, dynamic>{};
    applyTo = row['apply-to'] as String? ?? 'all';
    void field(String key, [String fallback = '']) =>
        fields[key] = TextEditingController(text: row[key]?.toString() ?? fallback);
    switch (widget.resource) {
      case _Resource.users:
        field('name');
        fields['tags'] = TextEditingController(text: _tagText(row['tags']));
        fields['password'] = TextEditingController();
      case _Resource.permissions:
        field('user');
        field('vhost', '/');
        for (final key in ['configure', 'write', 'read']) {
          field(key, r'^$');
        }
      case _Resource.policies:
        field('name');
        field('vhost', '/');
        field('pattern');
        field('priority', '0');
        fields['definition'] = TextEditingController(
          text: const JsonEncoder.withIndent('  ').convert(row['definition'] ?? {}),
        );
      case _Resource.vhosts:
        field('name');
        fields['description'] = TextEditingController(text: _vhostField(row, 'description')?.toString() ?? '');
        fields['tags'] = TextEditingController(text: _tagText(_vhostField(row, 'tags')));
    }
  }

  @override
  void dispose() {
    fields['password']?.clear();
    for (final controller in fields.values) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    if (saving) return;
    final l = context.l10n;
    errors.clear();
    String value(String key) => fields[key]!.text;
    final request = <String, dynamic>{'op': 'put_${widget.resource.singular}', if (!editing) 'create_only': true};
    final identities = widget.resource.idFields;
    for (final field in identities) {
      final text = value(field);
      if (text.trim().isEmpty) errors[field] = l.rabbitAdminRequired;
      request[field] = text;
    }
    switch (widget.resource) {
      case _Resource.users:
        if (value('password').isEmpty) errors['password'] = l.rabbitAdminRequired;
        request['tags'] = value('tags');
      case _Resource.permissions:
        for (final key in ['configure', 'write', 'read']) {
          request[key] = value(key);
        }
      case _Resource.policies:
        if (value('pattern').isEmpty) errors['pattern'] = l.rabbitAdminRequired;
        request['pattern'] = value('pattern');
        final number = int.tryParse(value('priority'));
        if (number == null) errors['priority'] = l.rabbitAdminInvalidPriority;
        request['priority'] = number;
        request['apply_to'] = applyTo;
        try {
          final json = jsonDecode(value('definition'));
          if (json is! Map<String, dynamic> || json.isEmpty) throw const FormatException();
          request['definition'] = json;
        } on FormatException {
          errors['definition'] = l.rabbitAdminInvalidJson;
        }
      case _Resource.vhosts:
        request['description'] = value('description');
        request['tags'] = value('tags');
    }
    if (errors.isNotEmpty) {
      setState(() {});
      return;
    }
    setState(() {
      saving = true;
      failure = null;
    });
    final secret = fields['password'];
    final bytes = secret == null ? null : utf8.encode(secret.text);
    try {
      await widget.onSave(request, password: bytes);
      if (mounted) widget.onSaved();
    } catch (error) {
      if (mounted) setState(() => failure = error);
    } finally {
      bytes?.fillRange(0, bytes.length, 0);
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final identities = widget.resource.idFields;
    Widget field(String key, String label, {String? hint, bool multi = false, bool mono = false}) {
      final secret = key == 'password';
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4,
        children: [
          Text(label, style: GlassTokens.of(context).typography.caption),
          if (multi)
            Semantics(
              label: label,
              child: TextField(
                key: ValueKey('rabbit-admin-$key'),
                controller: fields[key],
                enabled: !saving,
                minLines: 3,
                maxLines: 8,
                keyboardType: TextInputType.multiline,
                autocorrect: false,
                enableSuggestions: false,
                style: GlassTokens.of(context).typography.mono,
                decoration: InputDecoration(errorText: errors[key]),
              ),
            )
          else
            GlassField(
              fieldKey: ValueKey('rabbit-admin-$key'),
              controller: fields[key],
              semanticLabel: label,
              enabled: !saving && !(editing && identities.contains(key)),
              secret: secret,
              mono: mono,
              errorText: errors[key],
              textInputAction: TextInputAction.next,
              keyboardType: key == 'priority' ? const TextInputType.numberWithOptions(signed: true) : null,
            ),
          if (hint != null) Text(hint, style: GlassTokens.of(context).typography.caption),
        ],
      );
    }

    final title = widget.resource.action(l, edit: editing);
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        if (widget.resource == _Resource.permissions)
          field('user', l.dbUsername)
        else
          field('name', widget.resource == _Resource.users ? l.dbUsername : l.commonName),
        if (fields.containsKey('vhost')) field('vhost', l.queuesVhost, mono: true),
        if (fields.containsKey('password'))
          field('password', l.dbPassword, hint: editing ? l.rabbitAdminPasswordHint : null),
        if (fields.containsKey('description')) field('description', l.commonDescription),
        if (fields.containsKey('tags')) field('tags', l.tagsLabel, hint: l.rabbitAdminTagsHint),
        if (widget.resource == _Resource.permissions) ...[
          field('configure', l.rabbitAdminConfigure, mono: true),
          field('write', l.rabbitAdminWrite, mono: true),
          field('read', l.rabbitAdminRead, mono: true),
        ],
        if (widget.resource == _Resource.policies) ...[
          field('pattern', l.rabbitAdminPattern, mono: true),
          field('definition', l.rabbitAdminDefinition, multi: true),
          field('priority', l.rabbitAdminPriority, mono: true),
          DropdownButtonFormField<String>(
            key: const ValueKey('rabbit-admin-apply-to'),
            initialValue: applyTo,
            isExpanded: true,
            decoration: InputDecoration(labelText: l.rabbitAdminApplyTo),
            items: [
              for (final option in {
                'all',
                'queues',
                'exchanges',
                'classic_queues',
                'quorum_queues',
                'streams',
                applyTo,
              })
                DropdownMenuItem(value: option, child: Text(_targetLabel(l, option))),
            ],
            onChanged: saving ? null : (v) => setState(() => applyTo = v!),
          ),
        ],
        if (failure != null)
          Semantics(
            liveRegion: true,
            child: Text(_adminError(l, failure!), style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ),
      ],
    );
    final submit = GlassButton.prominent(
      key: const ValueKey('rabbit-admin-save'),
      label: editing ? l.commonSave : l.commonCreate,
      onPressed: saving ? null : _submit,
    );
    final cancel = GlassButton(
      key: const ValueKey('rabbit-admin-cancel'),
      label: l.commonCancel,
      onPressed: saving ? null : widget.onCancel,
    );
    final fullForm = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        Semantics(header: true, child: Text(title, style: GlassTokens.of(context).typography.title2)),
        content,
        Wrap(spacing: 8, runSpacing: 8, children: [submit, cancel]),
      ],
    );
    if (widget.resource == _Resource.users) {
      return PopScope(
        canPop: !saving,
        child: Padding(
          padding: MediaQuery.viewInsetsOf(context),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final scrollActions = constraints.maxHeight < MediaQuery.textScalerOf(context).scale(240);
              return GlassDialog(
                key: const ValueKey('rabbit-admin-user-dialog'),
                width: 480,
                title: scrollActions ? null : title,
                content: SingleChildScrollView(child: scrollActions ? fullForm : content),
                primaryAction: scrollActions ? null : submit,
                secondaryActions: scrollActions ? const [] : [cancel],
              );
            },
          ),
        ),
      );
    }
    return SingleChildScrollView(
      padding: const EdgeInsets.all(12),
      child: Align(
        alignment: AlignmentDirectional.topStart,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: ContentSurface(child: fullForm),
        ),
      ),
    );
  }
}
