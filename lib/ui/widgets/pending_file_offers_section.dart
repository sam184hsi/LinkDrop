import 'package:material_ui/material_ui.dart';

import '../../models/transfer_record.dart';
import '../theme/app_theme.dart';
import 'glass_components.dart';

/// Shared pending file-offer confirmation banner shown in both Clipboard and Send pages.
class PendingFileOffersSection extends StatelessWidget {
  const PendingFileOffersSection({
    super.key,
    required this.title,
    required this.offers,
    required this.onAccept,
    required this.onDecline,
    this.bottomSpacing = 12,
  });

  final String title;
  final List<IncomingFileOffer> offers;
  final void Function(String offerId) onAccept;
  final void Function(String offerId) onDecline;
  final double bottomSpacing;

  @override
  Widget build(BuildContext context) {
    if (offers.isEmpty) return const SizedBox.shrink();
    final c = AppColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeading(
          title,
          trailing: QuietBadge(text: '${offers.length}'),
        ),
        ...offers.map(
          (offer) => GlassCard(
            radius: 18,
            padding: const EdgeInsets.all(13),
            margin: const EdgeInsets.only(bottom: 10),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: c.accentSoft,
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(
                    Icons.insert_drive_file_outlined,
                    size: 20,
                    color: c.accent,
                  ),
                ),
                const SizedBox(width: 11),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        offer.fileName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${offer.formattedSize} · 来自 ${offer.senderName}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: c.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                GlassButton(
                  label: '接收',
                  compact: true,
                  onTap: () => onAccept(offer.offerId),
                ),
                const SizedBox(width: 6),
                GlassButton(
                  label: '忽略',
                  primary: false,
                  compact: true,
                  onTap: () => onDecline(offer.offerId),
                ),
              ],
            ),
          ),
        ),
        SizedBox(height: bottomSpacing),
      ],
    );
  }
}
