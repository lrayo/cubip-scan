import 'package:material_ui/material_ui.dart';

import '../catalog/catalog_api.dart';
import '../inventory/receipt_api.dart';
import '../net/api_error.dart';
import '../rfid/inventory_store.dart';
import '../rfid/rfid_client.dart';
import '../state/app_controller.dart';
import '../theme/cubip_theme.dart';
import 'location_screen.dart';

class InventoryScreen extends StatelessWidget {
  const InventoryScreen({super.key, required this.controller});

  final AppController controller;

  Future<void> _handleLogout(BuildContext context) async {
    final pending = controller.totalPendingCount;
    if (pending <= 0) {
      await controller.logout();
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: CubipColors.navyRaised,
        title: const Text('Envíos pendientes'),
        content: Text(
          'Tienes $pending envío${pending == 1 ? '' : 's'} pendiente${pending == 1 ? '' : 's'}. '
          'Se guardarán para tu usuario y solo se enviarán cuando vuelvas a iniciar sesión.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(false),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            key: const Key('confirm-logout-with-pending'),
            onPressed: () => Navigator.of(dialogCtx).pop(true),
            child: const Text('Cerrar sesión'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await controller.logout();
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final entries = controller.store.entries;
        final canRun =
            controller.connection == ReaderConnectionState.connected ||
                controller.demoMode;
        return Scaffold(
          appBar: AppBar(title: const Text('Lectura')),
          body: ListView(
            padding: const EdgeInsets.only(bottom: 24),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (!controller.demoMode && controller.tenantMismatchError != null) ...[
                      Card(
                        key: const Key('inventory-tenant-mismatch'),
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                controller.tenantMismatchError!,
                                style: const TextStyle(color: Color(0xFFFF8A80), height: 1.3),
                              ),
                              const SizedBox(height: 8),
                              OutlinedButton(
                                key: const Key('inventory-tenant-mismatch-logout'),
                                onPressed: () => _handleLogout(context),
                                child: const Text('Cerrar sesión'),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                    if (!controller.demoMode && controller.permissionsError != null) ...[
                      Card(
                        key: const Key('permissions-error-banner'),
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  controller.permissionsError!,
                                  style: const TextStyle(color: Colors.orangeAccent, fontSize: 12),
                                ),
                              ),
                              TextButton(
                                key: const Key('retry-permissions'),
                                onPressed: controller.permissionsLoading
                                    ? null
                                    : controller.loadPermissions,
                                child: const Text('Reintentar'),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                    if (!controller.demoMode) ...[
                      Wrap(
                        spacing: 8,
                        children: [
                          ChoiceChip(
                            key: const Key('scan-mode-readonly'),
                            label: const Text('Solo lectura'),
                            visualDensity: VisualDensity.compact,
                            selected: controller.scanMode == ScanScreenMode.readOnly ||
                                !controller.canReceiveInSelectedWarehouse,
                            onSelected: (_) =>
                                controller.setScanMode(ScanScreenMode.readOnly),
                          ),
                          if (controller.canReceiveInSelectedWarehouse)
                            ChoiceChip(
                              key: const Key('scan-mode-receive'),
                              label: const Text('Ingresar'),
                              visualDensity: VisualDensity.compact,
                              selected: controller.scanMode == ScanScreenMode.receive,
                              onSelected: (_) =>
                                  controller.setScanMode(ScanScreenMode.receive),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                    ],
                    Row(
                      children: [
                        _StatChip(label: 'Únicos', value: '${controller.store.uniqueCount}'),
                        const SizedBox(width: 8),
                        _StatChip(label: 'Lecturas', value: '${controller.store.totalReads}'),
                        const Spacer(),
                        if (controller.inventoryRunning)
                          const Text('En curso', style: TextStyle(color: CubipColors.cyanSoft)),
                      ],
                    ),
                    if (controller.demoMode || controller.canPublishReads || controller.pendingCount > 0) ...[
                      const SizedBox(height: 8),
                      _SyncIndicator(
                        pending: controller.pendingCount,
                        sent: controller.sentCount,
                        onClearPending: controller.pendingCount > 0
                            ? controller.clearPendingReads
                            : null,
                      ),
                    ],
                    if (controller.scanMode == ScanScreenMode.readOnly || (!controller.demoMode && !controller.canReceiveInSelectedWarehouse)) ...[
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 6,
                        children: [
                          ChoiceChip(
                            key: const Key('count-mode-single'),
                            label: const Text('Solo 1'),
                            visualDensity: VisualDensity.compact,
                            selected: controller.receiptCountMode ==
                                ReceiptCountMode.uniquePerTag,
                            onSelected: (_) => controller.setReceiptCountMode(
                              ReceiptCountMode.uniquePerTag,
                            ),
                          ),
                          ChoiceChip(
                            key: const Key('count-mode-multiple'),
                            label: const Text('Varios'),
                            visualDensity: VisualDensity.compact,
                            selected: controller.receiptCountMode ==
                                ReceiptCountMode.multiple,
                            onSelected: (_) => controller.setReceiptCountMode(
                              ReceiptCountMode.multiple,
                            ),
                          ),
                        ],
                      ),
                      if (controller.lastKnownAssignment != null) ...[
                        const SizedBox(height: 8),
                        _KnownTagInfoCard(
                          assignment: controller.lastKnownAssignment!,
                          hasSelectedLocation: true,
                          onUseLocation: controller.useKnownTagLocation,
                        ),
                      ] else if (controller.lastUnregisteredEpc != null) ...[
                        const SizedBox(height: 8),
                        _UnknownTagInfoCard(
                          epc: controller.lastUnregisteredEpc!,
                        ),
                      ],
                    ] else ...[
                      if (controller.canMoveInSelectedWarehouse &&
                          controller.pendingMovePrompt != null &&
                          controller.selectedLocation != null) ...[
                        const SizedBox(height: 8),
                        _MoveTagPromptCard(
                          prompt: controller.pendingMovePrompt!,
                          targetLocationCode: controller.selectedLocation!.code,
                          busy: controller.movingTag,
                          onIgnore: controller.dismissMovePendingTag,
                          onConfirmMove: controller.confirmMovePendingTag,
                        ),
                      ] else if (controller.lastKnownAssignment != null) ...[
                        const SizedBox(height: 8),
                        _KnownTagInfoCard(
                          assignment: controller.lastKnownAssignment!,
                          hasSelectedLocation: controller.selectedLocation != null,
                          onUseLocation: controller.useKnownTagLocation,
                        ),
                      ],
                      const SizedBox(height: 8),
                      _LocationBar(controller: controller),
                      if (!controller.demoMode) ...[
                        const SizedBox(height: 8),
                        _ReceiptCard(controller: controller),
                      ],
                    ],
                    if (controller.syncError != null) ...[
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              controller.syncError!,
                              key: const Key('sync-error'),
                              style: const TextStyle(color: Color(0xFFFF8A80), height: 1.3),
                            ),
                          ),
                          TextButton(
                            key: const Key('retry-sync'),
                            onPressed: controller.retryBlockedReads,
                            child: const Text('Reintentar envío'),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      key: const Key('start-inventory'),
                      onPressed: canRun && !controller.inventoryRunning
                          ? controller.startInventory
                          : null,
                      icon: const Icon(Icons.play_arrow),
                      label: const Text('Iniciar'),
                    ),
                    OutlinedButton.icon(
                      key: const Key('stop-inventory'),
                      onPressed: controller.inventoryRunning
                          ? controller.stopInventory
                          : null,
                      icon: const Icon(Icons.stop),
                      label: const Text('Detener'),
                    ),
                    OutlinedButton.icon(
                      key: const Key('clear-inventory'),
                      onPressed: entries.isEmpty ? null : controller.clearInventory,
                      icon: const Icon(Icons.clear_all),
                      label: const Text('Limpiar'),
                    ),
                    OutlinedButton.icon(
                      key: const Key('export-csv'),
                      onPressed: entries.isEmpty ? null : () => controller.exportCsv(),
                      icon: const Icon(Icons.ios_share),
                      label: const Text('Exportar CSV'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              const Divider(height: 1),
              if (entries.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 20, vertical: 32),
                  child: Center(
                    child: Text(
                      'Sin lecturas. Pulsa Iniciar para ver las etiquetas.',
                      style: TextStyle(color: CubipColors.muted),
                      textAlign: TextAlign.center,
                    ),
                  ),
                )
              else
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Column(
                    children: [
                      for (var i = 0; i < entries.length; i++) ...[
                        if (i > 0) const SizedBox(height: 8),
                        _TagTile(
                          entry: entries[i],
                          assignment: controller.knownEpcs[entries[i].epc.toUpperCase()],
                          isUnregistered: controller.unregisteredEpcs
                              .contains(entries[i].epc.toUpperCase()),
                          onRemove: controller.demoMode
                              ? null
                              : () => controller.removeTag(entries[i].epc),
                        ),
                      ],
                    ],
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _StatChip extends StatelessWidget {
  const _StatChip({required this.label, required this.value});
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: CubipColors.navyRaised,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: CubipColors.border, width: 0.6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(color: CubipColors.muted, fontSize: 11)),
          Text(
            value,
            style: const TextStyle(
              fontFamily: CubipTheme.displayFamily,
              fontWeight: FontWeight.w600,
              fontSize: 18,
            ),
          ),
        ],
      ),
    );
  }
}

class _TagTile extends StatelessWidget {
  const _TagTile({
    required this.entry,
    this.assignment,
    this.isUnregistered = false,
    this.onRemove,
  });
  final InventoryEntry entry;
  final EpcAssignment? assignment;
  final bool isUnregistered;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final time =
        '${entry.lastSeen.hour.toString().padLeft(2, '0')}:${entry.lastSeen.minute.toString().padLeft(2, '0')}:${entry.lastSeen.second.toString().padLeft(2, '0')}';
    final locParts = assignment == null
        ? const <String>[]
        : <String>[
            if (assignment!.locationCode.isNotEmpty) assignment!.locationCode,
            if (assignment!.locationName.isNotEmpty &&
                assignment!.locationName != assignment!.locationCode)
              assignment!.locationName,
          ];
    final prodParts = assignment == null
        ? const <String>[]
        : <String>[
            if (assignment!.productName.isNotEmpty) assignment!.productName,
            if (assignment!.productSku.isNotEmpty &&
                assignment!.productSku != assignment!.productName)
              assignment!.productSku,
          ];
    final locLabel =
        locParts.isNotEmpty ? locParts.join(' · ') : 'otro cuadrante';
    return Card(
      child: ListTile(
        title: Text(
          entry.epc,
          style: const TextStyle(
            fontFamily: 'IBMPlexSans',
            fontWeight: FontWeight.w600,
            letterSpacing: 0.4,
            fontSize: 14,
          ),
        ),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (assignment != null)
              Text(
                'Ubicación: $locLabel${prodParts.isNotEmpty ? ' (${prodParts.join(' / ')})' : ''}',
                style: const TextStyle(
                  color: CubipColors.cyanSoft,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              )
            else if (isUnregistered)
              const Text(
                'Sin registrar en la web',
                style: TextStyle(color: CubipColors.muted, fontSize: 12),
              ),
            Text(
              [
                'Señal ${entry.rssi} dBm',
                'Ant. ${entry.antenna}',
                if (entry.tid != null) 'TID ${entry.tid}',
                time,
              ].join('  ·  '),
              style: const TextStyle(color: CubipColors.secondary, fontSize: 12),
            ),
          ],
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircleAvatar(
              backgroundColor: const Color(0x3314B8C8),
              foregroundColor: CubipColors.cyanSoft,
              child: Text('${entry.count}'),
            ),
            if (onRemove != null) ...[
              const SizedBox(width: 4),
              IconButton(
                key: Key('remove-tag-${entry.epc}'),
                tooltip: 'Quitar etiqueta',
                icon: const Icon(Icons.close, size: 18),
                onPressed: onRemove,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _MoveTagPromptCard extends StatelessWidget {
  const _MoveTagPromptCard({
    required this.prompt,
    required this.targetLocationCode,
    required this.busy,
    required this.onIgnore,
    required this.onConfirmMove,
  });

  final EpcAssignment prompt;
  final String targetLocationCode;
  final bool busy;
  final VoidCallback onIgnore;
  final Future<bool> Function() onConfirmMove;

  @override
  Widget build(BuildContext context) {
    final fromLabel =
        prompt.locationCode.isNotEmpty ? prompt.locationCode : 'otro cuadrante';
    final skuLabel =
        prompt.productSku.isNotEmpty ? prompt.productSku : 'artículo';
    return Container(
      key: const Key('move-tag-prompt'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0x2614B8C8),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: CubipColors.cyanSoft, width: 1),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Etiqueta ya registrada en $fromLabel',
            style: const TextStyle(
              fontWeight: FontWeight.w700,
              color: CubipColors.cyanSoft,
              fontSize: 13,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            '${prompt.epc} ($skuLabel) ya existe. ¿Deseas moverla a $targetLocationCode?',
            style: const TextStyle(fontSize: 12),
          ),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  OutlinedButton(
                    key: const Key('ignore-move-tag'),
                    onPressed: busy ? null : onIgnore,
                    child: const Text('Ignorar'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    key: const Key('confirm-move-tag'),
                    onPressed: busy ? null : onConfirmMove,
                    child: Text(busy ? 'Moviendo…' : 'Mover aquí'),
                  ),
                ],
              ),
            ],
          ),
        );
  }
}

class _KnownTagInfoCard extends StatelessWidget {
  const _KnownTagInfoCard({
    required this.assignment,
    required this.hasSelectedLocation,
    required this.onUseLocation,
  });

  final EpcAssignment assignment;
  final bool hasSelectedLocation;
  final VoidCallback onUseLocation;

  @override
  Widget build(BuildContext context) {
    final prodName = assignment.productName.isNotEmpty
        ? assignment.productName
        : assignment.productSku;
    final prodLabel = assignment.productSku.isNotEmpty &&
            assignment.productSku != prodName
        ? '$prodName (${assignment.productSku})'
        : (prodName.isNotEmpty ? prodName : 'Sin artículo');
    final locParts = <String>[
      if (assignment.locationCode.isNotEmpty) assignment.locationCode,
      if (assignment.locationName.isNotEmpty &&
          assignment.locationName != assignment.locationCode)
        assignment.locationName,
    ];
    final routeLabel =
        locParts.isNotEmpty ? locParts.join(' · ') : 'Sin ubicación asignada';
    return Container(
      key: const Key('known-tag-info'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: CubipColors.navyRaised,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: CubipColors.cyanSoft, width: 0.8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Etiqueta identificada',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: CubipColors.cyanSoft,
              fontSize: 13,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'Artículo: $prodLabel',
            style: const TextStyle(fontSize: 12),
          ),
          Text(
            'Ubicación / Ruta: $routeLabel',
            style: const TextStyle(fontSize: 12, color: CubipColors.secondary),
          ),
          if (!hasSelectedLocation && assignment.locationId != null) ...[
            const SizedBox(height: 6),
            OutlinedButton(
              key: const Key('use-known-location'),
              onPressed: onUseLocation,
              child: const Text('Usar esta ubicación'),
            ),
          ],
        ],
      ),
    );
  }
}

class _UnknownTagInfoCard extends StatelessWidget {
  const _UnknownTagInfoCard({required this.epc});

  final String epc;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const Key('unknown-tag-info'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: CubipColors.navyRaised,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: CubipColors.border, width: 0.8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Etiqueta no registrada',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              fontSize: 13,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'El código $epc aún no está asignado en el sistema.',
            style: const TextStyle(fontSize: 12, color: CubipColors.secondary),
          ),
        ],
      ),
    );
  }
}

class _LocationBar extends StatelessWidget {
  const _LocationBar({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final location = controller.selectedLocation;
    final pinning = controller.pinningLocation;
    return Container(
      key: const Key('location-bar'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: CubipColors.navyRaised,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: CubipColors.border, width: 0.6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                pinning ? Icons.sensors : Icons.place_outlined,
                size: 18,
                color: CubipColors.cyanSoft,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  pinning
                      ? 'Acerca la etiqueta del bin…'
                      : location == null
                          ? 'Sin ubicación (se envía igual)'
                          : 'Ubicación actual: ${location.code}',
                  key: const Key('location-label'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              if (location != null && !pinning)
                TextButton(
                  key: const Key('clear-location'),
                  onPressed: controller.clearLocation,
                  child: const Text('Quitar'),
                ),
              if (pinning)
                TextButton(
                  key: const Key('cancel-pin-location'),
                  onPressed: controller.cancelPinLocation,
                  child: const Text('Cancelar'),
                ),
            ],
          ),
          if (!pinning) ...[
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                OutlinedButton(
                  key: const Key('start-pin-location'),
                  onPressed: controller.startPinLocation,
                  child: const Text('Fijar ubicación'),
                ),
                OutlinedButton(
                  key: const Key('choose-location'),
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => LocationScreen(controller: controller),
                      ),
                    );
                  },
                  child: const Text('Elegir'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _SyncIndicator extends StatelessWidget {
  const _SyncIndicator({
    required this.pending,
    required this.sent,
    this.onClearPending,
  });

  final int pending;
  final int sent;
  final VoidCallback? onClearPending;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: const Key('sync-indicator'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: CubipColors.navyRaised,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: CubipColors.border, width: 0.6),
      ),
      child: Row(
        children: [
          const Icon(Icons.cloud_upload_outlined, size: 18, color: CubipColors.cyanSoft),
          const SizedBox(width: 8),
          Text(
            'Pendientes $pending',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          const SizedBox(width: 16),
          Text(
            'Enviadas $sent',
            style: const TextStyle(color: CubipColors.secondary),
          ),
          const Spacer(),
          if (pending > 0 && onClearPending != null)
            TextButton(
              key: const Key('clear-pending-reads'),
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                minimumSize: Size.zero,
              ),
              onPressed: onClearPending,
              child: const Text('Vaciar'),
            ),
        ],
      ),
    );
  }
}

class _ReceiptCard extends StatelessWidget {
  const _ReceiptCard({required this.controller});

  final AppController controller;

  Future<void> _openProductPicker(BuildContext context) async {
    if (controller.products.isEmpty && !controller.productsLoading) {
      await controller.loadProducts();
    }
    if (!context.mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: CubipColors.navyRaised,
      builder: (sheetCtx) => _ProductPickerSheet(controller: controller),
    );
  }

  Future<void> _editQuantityDialog(BuildContext context, int current) async {
    final qtyCtrl = TextEditingController(text: '${current > 0 ? current : 1}');
    final entered = await showDialog<int>(
      context: context,
      builder: (dialogCtx) => AlertDialog(
        backgroundColor: CubipColors.navyRaised,
        title: const Text('Cantidad a ingresar'),
        content: TextField(
          key: const Key('qty-dialog-input'),
          controller: qtyCtrl,
          keyboardType: TextInputType.number,
          autofocus: true,
          decoration: const InputDecoration(
            labelText: 'Unidades',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: const Text('Cancelar'),
          ),
          FilledButton(
            key: const Key('qty-dialog-confirm'),
            onPressed: () {
              final parsed = int.tryParse(qtyCtrl.text.trim());
              if (parsed != null && parsed > 0) {
                Navigator.of(dialogCtx).pop(parsed);
              }
            },
            child: const Text('Aplicar'),
          ),
        ],
      ),
    );
    qtyCtrl.dispose();
    if (entered != null && entered > 0) {
      controller.setManualReceiptQuantity(entered);
    }
  }

  @override
  Widget build(BuildContext context) {
    final product = controller.selectedProduct;
    final location = controller.selectedLocation;
    final count = controller.effectiveReceiptQuantity;
    final isMultiple = controller.receiptCountMode == ReceiptCountMode.multiple;
    final canSubmit = location != null &&
        product != null &&
        count > 0 &&
        !controller.hasPendingLookupEpcs &&
        !controller.hasFailedLookupEpcs &&
        !controller.submittingReceipt &&
        controller.receiptOverlap == null;

    return Container(
      key: const Key('receipt-card'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: CubipColors.navyRaised,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: CubipColors.border, width: 0.6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.inventory_2_outlined, size: 18, color: CubipColors.cyanSoft),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  product == null
                      ? 'Sin artículo seleccionado'
                      : 'Artículo: ${product.name} (${product.sku})',
                  key: const Key('selected-product-label'),
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              OutlinedButton(
                key: const Key('choose-or-create-product'),
                onPressed: () => _openProductPicker(context),
                child: Text(controller.canCreateProduct ? 'Elegir / Crear' : 'Elegir'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              ChoiceChip(
                key: const Key('count-mode-single'),
                label: const Text('Solo 1'),
                visualDensity: VisualDensity.compact,
                selected: !isMultiple,
                onSelected: (_) =>
                    controller.setReceiptCountMode(ReceiptCountMode.uniquePerTag),
              ),
              ChoiceChip(
                key: const Key('count-mode-multiple'),
                label: const Text('Varios'),
                visualDensity: VisualDensity.compact,
                selected: isMultiple,
                onSelected: (_) =>
                    controller.setReceiptCountMode(ReceiptCountMode.multiple),
              ),
              if (isMultiple) ...[
                OutlinedButton(
                  key: const Key('qty-dec'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(34, 32),
                    padding: EdgeInsets.zero,
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: count > 1
                      ? () => controller.adjustReceiptQuantity(-1)
                      : null,
                  child: const Text('−'),
                ),
                InkWell(
                  key: const Key('qty-edit'),
                  onTap: () => _editQuantityDialog(context, count),
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      border: Border.all(color: CubipColors.border),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '$count',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
                OutlinedButton(
                  key: const Key('qty-inc'),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(34, 32),
                    padding: EdgeInsets.zero,
                    visualDensity: VisualDensity.compact,
                  ),
                  onPressed: () => controller.adjustReceiptQuantity(1),
                  child: const Text('+'),
                ),
              ],
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              key: const Key('register-receipt-button'),
              onPressed: canSubmit ? () => controller.registerScannedReceipt() : null,
              icon: controller.submittingReceipt
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.add_box_outlined),
              label: Text('Registrar ingreso en cuadrante ($count)'),
            ),
          ),
          if (controller.hasFailedLookupEpcs) ...[
            const SizedBox(height: 8),
            Container(
              key: const Key('epc-lookup-error-banner'),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0x33FF8A80),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFFFF8A80), width: 0.6),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      controller.lookupError ??
                          'No se pudo verificar una o más etiquetas. Reintenta la consulta antes de registrar.',
                      style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 12),
                    ),
                  ),
                  TextButton(
                    key: const Key('retry-epc-lookup'),
                    onPressed: controller.retryFailedLookups,
                    child: const Text('Reintentar'),
                  ),
                ],
              ),
            ),
          ],
          if (controller.pendingReceipts.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              key: const Key('pending-receipts-card'),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0x22FFA726),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.orangeAccent, width: 0.6),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Ingresos pendientes de confirmar (${controller.pendingReceipts.length})',
                    style: const TextStyle(
                      color: Colors.orangeAccent,
                      fontWeight: FontWeight.w600,
                      fontSize: 12,
                    ),
                  ),
                  for (final pending in controller.pendingReceipts) ...[
                    const SizedBox(height: 6),
                    Text(
                      '${pending.quantity} unid. · ${pending.productSku} en ${pending.locationCode}'
                      '${pending.lastError != null ? ' — ${pending.lastError}' : ''}',
                      style: const TextStyle(fontSize: 12, color: CubipColors.paper),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        OutlinedButton(
                          key: Key('retry-pending-${pending.idempotencyKey}'),
                          onPressed: controller.submittingReceipt ||
                                  controller.receiptOverlap?.pending.idempotencyKey ==
                                      pending.idempotencyKey
                              ? null
                              : () => controller.retryPendingReceipt(pending.idempotencyKey),
                          child: const Text('Reintentar'),
                        ),
                        const SizedBox(width: 8),
                        TextButton(
                          key: Key('discard-pending-${pending.idempotencyKey}'),
                          onPressed: controller.submittingReceipt
                              ? null
                              : () => controller.discardPendingReceipt(pending.idempotencyKey),
                          child: const Text('Descartar'),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
          if (controller.receiptMessage != null) ...[
            const SizedBox(height: 6),
            Text(
              controller.receiptMessage!,
              key: const Key('receipt-message'),
              style: const TextStyle(color: CubipColors.cyanSoft, fontSize: 12),
            ),
          ],
          if (controller.receiptOverlap != null) ...[
            const SizedBox(height: 8),
            ReceiptOverlapPanel(
              key: ValueKey(
                controller.receiptOverlap!.overlaps
                    .map((row) => row.movementId)
                    .join(','),
              ),
              notice: controller.receiptOverlap!,
              busy: controller.submittingReceipt,
              validationMessage: controller.receiptError,
              onConfirm: controller.confirmOverlap,
              onDismiss: controller.dismissOverlap,
            ),
          ],
          if (controller.receiptError != null && controller.receiptOverlap == null) ...[
            const SizedBox(height: 6),
            Text(
              controller.receiptError!,
              key: const Key('receipt-error'),
              style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }
}

String formatOverlapWhen(DateTime? value) {
  if (value == null) return 'Sin dato';
  final local = value.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(local.day)}/${two(local.month)}/${local.year} ${two(local.hour)}:${two(local.minute)}';
}

/// Aviso de solape. Con permiso pide el motivo; sin permiso solo deja volver.
class ReceiptOverlapPanel extends StatefulWidget {
  const ReceiptOverlapPanel({
    super.key,
    required this.notice,
    required this.busy,
    required this.onConfirm,
    required this.onDismiss,
    this.validationMessage,
  });

  final ReceiptOverlapNotice notice;
  final bool busy;
  final String? validationMessage;
  final Future<bool> Function(String reason) onConfirm;
  final VoidCallback onDismiss;

  @override
  State<ReceiptOverlapPanel> createState() => _ReceiptOverlapPanelState();
}

class _ReceiptOverlapPanelState extends State<ReceiptOverlapPanel> {
  final _reasonCtrl = TextEditingController();

  @override
  void dispose() {
    _reasonCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final sorted = [...widget.notice.overlaps]..sort((a, b) {
        final ad = a.createdAt ?? DateTime.utc(1970);
        final bd = b.createdAt ?? DateTime.utc(1970);
        return bd.compareTo(ad);
      });
    final shown = sorted.take(5).toList(growable: false);
    final extra = sorted.length - shown.length;
    final allowed = widget.notice.canAcknowledge;
    final length = _reasonCtrl.text.trim().runes.length;
    final reasonOk =
        length >= overlapReasonMinChars && length <= overlapReasonMaxChars;

    return Container(
      key: const Key('receipt-overlap-panel'),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0x33E8B400),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: CubipColors.warning, width: 0.6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            rfidReceiptOverlapMessage,
            key: const Key('receipt-overlap-message'),
            style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
          ),
          const SizedBox(height: 8),
          for (final row in shown) ...[
            Text(
              '${row.movementNumber.isEmpty ? 'Sin número' : row.movementNumber}'
              ' · ${row.quantity.isEmpty ? 'Sin dato' : row.quantity}'
              ' · ${formatOverlapWhen(row.createdAt)}'
              ' · ${row.performedByName.isEmpty ? 'Sin asignar' : row.performedByName}',
              key: Key('overlap-row-${row.movementId}'),
              style: const TextStyle(fontSize: 12),
            ),
            const SizedBox(height: 4),
          ],
          if (extra > 0)
            Text(
              'y $extra más',
              key: const Key('overlap-more'),
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
            ),
          if (allowed) ...[
            const SizedBox(height: 8),
            TextField(
              key: const Key('overlap-reason'),
              controller: _reasonCtrl,
              minLines: 2,
              maxLines: 4,
              decoration: InputDecoration(
                labelText: 'Motivo',
                helperText: '$length/$overlapReasonMaxChars',
                border: const OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
            ),
            if (length > 0 && !reasonOk)
              Text(
                rfidOverlapReasonInvalidMessage,
                key: const Key('overlap-reason-hint'),
                style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 12),
              ),
            if (widget.validationMessage != null) ...[
              const SizedBox(height: 4),
              Text(
                widget.validationMessage!,
                key: const Key('overlap-validation'),
                style: const TextStyle(color: Color(0xFFFF8A80), fontSize: 12),
              ),
            ],
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                key: const Key('confirm-overlap'),
                onPressed: reasonOk && !widget.busy
                    ? () => widget.onConfirm(_reasonCtrl.text)
                    : null,
                child: const Text('Confirmar que es otra mercancía'),
              ),
            ),
          ] else ...[
            const SizedBox(height: 8),
            const Text(
              'Llama a tu jefe de bodega',
              key: Key('overlap-call-boss'),
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
          ],
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const Key('dismiss-overlap'),
              onPressed: widget.busy ? null : widget.onDismiss,
              child: const Text('Volver'),
            ),
          ),
        ],
      ),
    );
  }
}

class _ProductPickerSheet extends StatefulWidget {
  const _ProductPickerSheet({required this.controller});

  final AppController controller;

  @override
  State<_ProductPickerSheet> createState() => _ProductPickerSheetState();
}

class _ProductPickerSheetState extends State<_ProductPickerSheet> {
  final _searchCtrl = TextEditingController();
  final _nameCtrl = TextEditingController();
  final _skuCtrl = TextEditingController();
  bool _creating = false;
  String? _localError;

  @override
  void dispose() {
    _searchCtrl.dispose();
    _nameCtrl.dispose();
    _skuCtrl.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _localError = 'Escribe el nombre del artículo (ej. Caja).');
      return;
    }
    setState(() {
      _creating = true;
      _localError = null;
    });
    final created = await widget.controller.createQuickProduct(
      name: name,
      sku: _skuCtrl.text.trim(),
    );
    if (!mounted) return;
    setState(() => _creating = false);
    if (created != null) {
      Navigator.of(context).pop();
    } else {
      setState(() => _localError = widget.controller.receiptError ?? 'No se pudo crear.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 16, 20, 20 + bottomInset),
      child: ListenableBuilder(
        listenable: widget.controller,
        builder: (context, _) {
          final query = _searchCtrl.text.trim().toLowerCase();
          final filtered = widget.controller.products.where((p) {
            if (query.isEmpty) return true;
            return p.name.toLowerCase().contains(query) ||
                p.sku.toLowerCase().contains(query);
          }).toList();

          return SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Artículo del cuadrante',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontFamily: CubipTheme.displayFamily,
                        fontWeight: FontWeight.w700,
                      ),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('product-search-field'),
                  controller: _searchCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Buscar artículo existente',
                    prefixIcon: Icon(Icons.search),
                    border: OutlineInputBorder(),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: 8),
                if (widget.controller.productsLoading)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else if (filtered.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      widget.controller.canCreateProduct
                          ? 'No hay artículos que coincidan. Puedes crearlo abajo.'
                          : 'No hay artículos que coincidan.',
                      style: const TextStyle(color: CubipColors.muted, fontSize: 13),
                    ),
                  )
                else
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 200),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: filtered.length,
                      itemBuilder: (context, idx) {
                        final item = filtered[idx];
                        return ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          title: Text(item.name),
                          subtitle: Text('SKU: ${item.sku}'),
                          trailing: widget.controller.selectedProduct?.id == item.id
                              ? const Icon(Icons.check, color: CubipColors.cyanSoft)
                              : null,
                          onTap: () {
                            widget.controller.selectProduct(item);
                            Navigator.of(context).pop();
                          },
                        );
                      },
                    ),
                  ),
                if (widget.controller.canCreateProduct) ...[
                  const Divider(height: 24),
                  const Text(
                    'Crear artículo rápido (si no existe)',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const Key('quick-product-name'),
                    controller: _nameCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Nombre (ej. Caja)',
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (value) {
                      if (_skuCtrl.text.isEmpty) {
                        setState(() {});
                      }
                    },
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const Key('quick-product-sku'),
                    controller: _skuCtrl,
                    decoration: InputDecoration(
                      labelText: 'SKU (opcional)',
                      hintText: _nameCtrl.text.trim().isEmpty
                          ? 'CAJA'
                          : normalizeQuickSku('', fallbackName: _nameCtrl.text),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  if (_localError != null) ...[
                    const SizedBox(height: 8),
                    Text(_localError!, style: const TextStyle(color: Color(0xFFFF8A80))),
                  ],
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton(
                      key: const Key('quick-product-submit'),
                      onPressed: _creating ? null : _create,
                      child: Text(_creating ? 'Creando…' : 'Crear y seleccionar'),
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}
