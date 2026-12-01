-- Run as doadmin against database tickets_demo. Contains no secrets.
CREATE TABLE IF NOT EXISTS support_tickets (
  id             integer PRIMARY KEY,
  customer_email text        NOT NULL,
  subject        text        NOT NULL,
  body           text        NOT NULL,
  priority       text        NOT NULL CHECK (priority IN ('low','medium','high')),
  status         text        NOT NULL DEFAULT 'open' CHECK (status IN ('open','escalated','resolved')),
  escalated      boolean     NOT NULL DEFAULT false,
  reviewer_note  text,
  hours_waiting  integer     NOT NULL DEFAULT 0,
  updated_at     timestamptz NOT NULL DEFAULT now()
);

INSERT INTO support_tickets (id, customer_email, subject, body, priority, hours_waiting) VALUES
 (1,  'ana@example.com',    'Cannot reset password',        'Reset email never arrives.',                          'medium', 5),
 (2,  'ben@example.com',    'Invoice shows wrong amount',   'Charged twice for March.',                            'high',   30),
 (3,  'cara@example.com',   'Feature request: dark mode',   'Would love a dark theme.',                            'low',    70),
 (4,  'dev@example.com',    'API returns 500 intermittently','Started after yesterday''s deploy, about 5% of calls.','high',   12),
 (5,  'eli@example.com',    'How do I export data?',        'Looking for a CSV export option.',                    'low',    2),
 (6,  'fay@example.com',    'Account locked after travel',  'Locked out while abroad, need access for payroll.',   'high',   26),
 (7,  'gus@example.com',    'Droplet unreachable',          'Production droplet stopped responding 2 days ago.',   'high',   49),
 (8,  'hana@example.com',   'Billing address change',       'Please update to our new office.',                    'low',    8),
 (9,  'ivan@example.com',   'Slow dashboard',               'Dashboard takes 20s to load.',                        'medium', 20),
 (10, 'jo@example.com',     'Two-factor app lost',          'New phone, cannot log in.',                           'medium', 30),
 (11, 'kim@example.com',    'Thanks!',                      'Just wanted to say the team was great.',              'low',    1),
 (12, 'lee@example.com',    'Data loss suspected',          'Rows missing from our database after maintenance.',   'high',   3)
ON CONFLICT (id) DO NOTHING;

-- Duplicate-detection example: a link from a duplicate ticket to the original, plus near-duplicate rows.
ALTER TABLE support_tickets ADD COLUMN IF NOT EXISTS duplicate_of integer REFERENCES support_tickets(id);

INSERT INTO support_tickets (id, customer_email, subject, body, priority, hours_waiting) VALUES
 (13, 'ana@example.com',  'Password reset email not arriving', 'Reset email never arrives for my account.',                  'medium', 2),
 (14, 'ben@example.com',  'Charged twice for March invoice',   'I was charged twice for March, please refund one payment.',   'high',   6),
 (15, 'gus@example.com',  'Droplet unreachable (again)',       'Production droplet stopped responding and is still down.',    'high',   3),
 (16, 'dev@example.com',  'API returns 500 intermittently',    'Roughly 5 percent of API calls fail with a 500 since the deploy.', 'high', 1),
 (17, 'fay@example.com',  'Locked out while travelling',       'Account locked after travel, need access for payroll.',       'high',   4),
 (18, 'zoe@example.com',  'How do I export data?',             'Looking for a CSV export option.',                            'low',    2),
 (19, 'ana@example.com',  'Update our billing contact',        'Please change our billing contact to finance@example.org.',   'low',    1)
ON CONFLICT (id) DO NOTHING;
-- Intended outcome: 13, 14, 15, 16, 17 duplicate 1, 2, 7, 4, 6 (same customer, same issue).
-- 18 has the same text as 5 but a different customer (related, not a duplicate).
-- 19 is the same customer as 1 and 13 but a different issue (not a duplicate).

-- More duplicates (tickets 20 to 31), including chains and look-alikes the agent must not merge.
INSERT INTO support_tickets (id, customer_email, subject, body, priority, hours_waiting) VALUES
 (20, 'cara@example.com', 'Dark theme please',                   'Would really like a dark mode option in the dashboard.',        'low',    4),
 (21, 'hana@example.com', 'Change billing address',              'Our office moved, please update the billing address.',          'low',    5),
 (22, 'ivan@example.com', 'Dashboard extremely slow',            'The dashboard takes around 20 seconds to load every time.',     'medium', 7),
 (23, 'jo@example.com',   'Lost phone, locked out of 2FA',       'I got a new phone and cannot log in because of two-factor.',    'medium', 9),
 (24, 'lee@example.com',  'Missing rows after maintenance',      'Several rows are gone from our database since the maintenance.', 'high',   2),
 (25, 'eli@example.com',  'CSV export?',                         'Is there a way to export my data as CSV?',                      'low',    1),
 (26, 'ben@example.com',  'Double charge on March invoice',      'March invoice charged twice, please refund the extra payment.', 'high',   3),
 (27, 'kim@example.com',  'Question about last invoice',         'Can you explain the line items on our last invoice?',           'low',    6),
 (28, 'dev@example.com',  'Webhook signature mismatch',          'Webhook signatures fail validation since we rotated the secret.', 'medium', 8),
 (29, 'uma@example.com',  'Dashboard takes 20s to load',         'Dashboard takes 20s to load.',                                  'medium', 3),
 (30, 'hana@example.com', 'Invoice PDF is blank',                'The PDF download of our invoice is empty.',                     'medium', 4),
 (31, 'gus@example.com',  'Droplet still unreachable',           'Our production droplet is still not responding.',               'high',   2)
ON CONFLICT (id) DO NOTHING;
-- Intended outcome: 20, 21, 22, 23, 24, 25 duplicate 3, 8, 9, 10, 12, 5 (same customer, same issue).
-- 26 duplicates 2 (not 14: 14 is itself a duplicate, so the original is 2); 31 duplicates 7 (not 15).
-- 27, 28, 30 share a customer with an older ticket but describe a different issue (not duplicates).
-- 29 has the same text as 9 from a different customer (related, not a duplicate).
