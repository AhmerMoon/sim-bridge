import 'package:flutter/material.dart';

class BridgeAuthForm extends StatefulWidget {
  const BridgeAuthForm({
    super.key,
    required this.busy,
    required this.onSubmit,
    this.onResetPassword,
  });

  final Future<void> Function(String email)? onResetPassword;
  final bool busy;
  final Future<void> Function(
    bool register,
    String name,
    String phone,
    String email,
    String password,
  )
  onSubmit;

  @override
  State<BridgeAuthForm> createState() => _BridgeAuthFormState();
}

class _BridgeAuthFormState extends State<BridgeAuthForm> {
  final _form = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _phone = TextEditingController();
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _confirm = TextEditingController();
  bool _register = false;
  bool _hidden = true;
  bool _resetting = false;

  Future<void> _resetPassword() async {
    final email = _email.text.trim();
    if (!RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Enter your account email first.')),
      );
      return;
    }
    setState(() => _resetting = true);
    try {
      await widget.onResetPassword!(email);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Check your email for a password reset link. Check Spam too.',
            ),
          ),
        );
      }
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              error is FormatException
                  ? error.message
                  : 'Could not send the reset link. Try again.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _resetting = false);
    }
  }

  @override
  void dispose() {
    for (final field in [_name, _phone, _email, _password, _confirm]) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    if (widget.busy || !_form.currentState!.validate()) return;
    await widget.onSubmit(
      _register,
      _name.text.trim(),
      _phone.text.trim(),
      _email.text.trim(),
      _password.text,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 28),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Container(
            padding: const EdgeInsets.all(26),
            decoration: BoxDecoration(
              color: colors.surface,
              borderRadius: BorderRadius.circular(28),
              border: Border.all(color: colors.outlineVariant),
              boxShadow: [
                BoxShadow(
                  color: colors.shadow.withValues(alpha: 0.07),
                  blurRadius: 32,
                  offset: const Offset(0, 14),
                ),
              ],
            ),
            child: Form(
              key: _form,
              child: AutofillGroup(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Align(
                      alignment: Alignment.centerLeft,
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(18),
                        child: Image.asset(
                          'assets/images/logo.png',
                          width: 70,
                          height: 70,
                          cacheWidth: 210,
                        ),
                      ),
                    ),
                    const SizedBox(height: 22),
                    Text(
                      _register ? 'Create your account' : 'Welcome back',
                      style: theme.textTheme.headlineMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                        letterSpacing: -1,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      _register
                          ? 'Connect your phones with Sim Bridge.'
                          : 'Your calls and messages, together.',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 24),
                    if (_register) ...[
                      TextFormField(
                        controller: _name,
                        decoration: const InputDecoration(
                          labelText: 'Name',
                          prefixIcon: Icon(Icons.person_outline),
                        ),
                        autofillHints: const [AutofillHints.name],
                        validator: (value) =>
                            value!.trim().isEmpty ? 'Enter your name.' : null,
                      ),
                      const SizedBox(height: 14),
                      TextFormField(
                        controller: _phone,
                        decoration: const InputDecoration(
                          labelText: 'Mobile number',
                          hintText: '+923001234567',
                          prefixIcon: Icon(Icons.phone_outlined),
                        ),
                        keyboardType: TextInputType.phone,
                        autofillHints: const [AutofillHints.telephoneNumber],
                        validator: (value) =>
                            RegExp(
                              r'^\+?[0-9 ()-]{10,20}$',
                            ).hasMatch(value!.trim())
                            ? null
                            : 'Enter a valid mobile number.',
                      ),
                      const SizedBox(height: 14),
                    ],
                    TextFormField(
                      controller: _email,
                      decoration: const InputDecoration(
                        labelText: 'Email',
                        prefixIcon: Icon(Icons.mail_outline),
                      ),
                      keyboardType: TextInputType.emailAddress,
                      autocorrect: false,
                      enableSuggestions: false,
                      textInputAction: TextInputAction.next,
                      autofillHints: [
                        _register
                            ? AutofillHints.email
                            : AutofillHints.username,
                      ],
                      validator: (value) =>
                          RegExp(
                            r'^[^\s@]+@[^\s@]+\.[^\s@]+$',
                          ).hasMatch(value!.trim())
                          ? null
                          : 'Enter a valid email.',
                    ),
                    const SizedBox(height: 14),
                    TextFormField(
                      controller: _password,
                      decoration: InputDecoration(
                        labelText: 'Password',
                        prefixIcon: const Icon(Icons.lock_outline),
                        suffixIcon: IconButton(
                          tooltip: _hidden ? 'Show password' : 'Hide password',
                          onPressed: () => setState(() => _hidden = !_hidden),
                          icon: Icon(
                            _hidden
                                ? Icons.visibility_outlined
                                : Icons.visibility_off_outlined,
                          ),
                        ),
                      ),
                      obscureText: _hidden,
                      autocorrect: false,
                      enableSuggestions: false,
                      textInputAction: _register
                          ? TextInputAction.next
                          : TextInputAction.done,
                      autofillHints: [
                        _register
                            ? AutofillHints.newPassword
                            : AutofillHints.password,
                      ],
                      validator: (value) => value!.isEmpty
                          ? 'Enter your password.'
                          : _register && value.length < 8
                          ? 'Use at least 8 characters.'
                          : null,
                      onFieldSubmitted: (_) {
                        if (!_register) _submit();
                      },
                    ),
                    if (!_register && widget.onResetPassword != null)
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton(
                          onPressed: widget.busy || _resetting
                              ? null
                              : _resetPassword,
                          child: Text(
                            _resetting
                                ? 'Sending reset link...'
                                : 'Forgot password?',
                          ),
                        ),
                      ),
                    if (_register) ...[
                      const SizedBox(height: 14),
                      TextFormField(
                        controller: _confirm,
                        decoration: const InputDecoration(
                          labelText: 'Confirm password',
                          prefixIcon: Icon(Icons.lock_outline),
                        ),
                        obscureText: true,
                        validator: (value) => value != _password.text
                            ? 'Passwords must match.'
                            : null,
                        onFieldSubmitted: (_) => _submit(),
                      ),
                    ],
                    const SizedBox(height: 22),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                      ),
                      onPressed: widget.busy ? null : _submit,
                      child: Text(_register ? 'Create account' : 'Sign in'),
                    ),
                    const SizedBox(height: 10),
                    TextButton(
                      onPressed: widget.busy
                          ? null
                          : () => setState(() {
                              _register = !_register;
                              _form.currentState?.reset();
                              _password.clear();
                              _confirm.clear();
                            }),
                      child: Text(
                        _register
                            ? 'Already registered? Sign in'
                            : 'New here? Create an account',
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
