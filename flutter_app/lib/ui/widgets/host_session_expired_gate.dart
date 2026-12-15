import 'package:fa/l10n/l10n_ext.dart';
import 'package:fa/ui/widgets/product_brand.dart';
import 'package:fa_ui/fa_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// Full-screen host-only auth recovery after a TERMINAL refresh rejection.
/// Offline/transient failures never render this gate: the user's work stays
/// visible and interactive in that case. The action starts the product's
/// declared OAuth return flow, so the host brings the user back to /agent/.
final class HostSessionExpiredGate extends StatelessWidget {
  const HostSessionExpiredGate({
    required this.product,
    required this.onSignIn,
    super.key,
  });

  final FaProductConfig product;
  final VoidCallback onSignIn;

  @override
  Widget build(BuildContext context) {
    final colors = FahColors.of(context);
    final l10n = context.l10n;
    return Material(
      key: const ValueKey('hostSessionExpiredGate'),
      color: colors.bg,
      child: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Container(
              constraints: const BoxConstraints(maxWidth: 440),
              padding: const EdgeInsets.all(32),
              decoration: BoxDecoration(
                color: colors.panel,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: colors.dim.withValues(alpha: .25)),
              ),
              child: Semantics(
                container: true,
                liveRegion: true,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ProductBrandMark(productConfig: product, size: 56),
                    const SizedBox(height: 16),
                    Text(
                      product.displayName,
                      style: TextStyle(
                        color: colors.dim,
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      l10n.networkSessionExpired,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: colors.text,
                        fontSize: 24,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      l10n.hostSessionExpiredBody,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: colors.dim,
                        fontSize: 14,
                        height: 1.45,
                      ),
                    ),
                    const SizedBox(height: 24),
                    FaButton(
                      key: const ValueKey('hostSessionExpiredSignIn'),
                      label: l10n.hostSessionExpiredAction,
                      onPressed: onSignIn,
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
