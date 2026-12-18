import { Order } from "effect";

const names = ["b", "a"];

export const byLocale = names.toSorted((a, b) => a.localeCompare(b)); // ✗
export const byCodeUnit = names.toSorted(Order.String);
