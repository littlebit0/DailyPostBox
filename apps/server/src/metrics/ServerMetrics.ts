/** Counters for estimating per-account server cost (issue #49). Counts only: no mail content. */
export class ServerMetrics {
  imapConnects = 0;
  imapReconnects = 0;
  pushNotifications = 0;
  aiCalls = 0;
  sends = 0;
  readonly startedAt = Date.now();
}
