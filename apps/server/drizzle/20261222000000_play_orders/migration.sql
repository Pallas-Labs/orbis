-- The newest play taken from each key. A play that lands after a newer one of its device changes nothing.
CREATE TABLE `play_orders` (
  `key_id` text PRIMARY KEY,
  `number` integer NOT NULL,
  `person_id` text NOT NULL,
  `run` text NOT NULL
);
