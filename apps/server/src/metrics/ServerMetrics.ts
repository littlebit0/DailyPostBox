/** Counters for estimating per-account server cost (issue #49). Counts only: no mail content. */
export class ServerMetrics {
  imapConnects = 0;
  imapReconnects = 0;
  /** New mail that was handed to the push notifier (one per message). */
  newMailNotifications = 0;
  /** Push messages actually sent to a device (one per device per message). */
  pushDeliveries = 0;
  aiCalls = 0;
  sends = 0;
  readonly startedAt = Date.now();
}
