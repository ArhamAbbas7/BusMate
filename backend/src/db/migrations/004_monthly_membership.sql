-- Monthly membership: one month from the day the passenger pays, renewing on the same date.
-- A member can now pay for next month while this month is still running, so one person + route may
-- have one active AND one pending subscription at the same time (it was one per cohort before).
DROP INDEX IF EXISTS uq_subs_live;
CREATE UNIQUE INDEX IF NOT EXISTS uq_subs_active ON subscriptions(subscriber_id, route_id) WHERE status = 'active';
CREATE UNIQUE INDEX IF NOT EXISTS uq_subs_pending ON subscriptions(subscriber_id, route_id) WHERE status = 'pending';
