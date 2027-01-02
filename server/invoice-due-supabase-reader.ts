import type { InvoiceDueReader } from "./invoice-due-query";
import type { supabaseAdmin } from "./supabase-admin";

// The SDK's full generic builder is intentionally not structurally compared
// to the portable fluent graph. Adapt each existing SDK call at the Node
// boundary, returning the same minimal read shape and no write capability.
export function invoiceDueReaderFromSupabase(admin: ReturnType<typeof supabaseAdmin>): InvoiceDueReader {
  return {
    from(table) {
      return {
        select(columns) {
          let query = admin.from(table).select(columns);
          type Filter = ReturnType<ReturnType<InvoiceDueReader["from"]>["select"]>;
          const filter: Filter = {
            eq(column, value) { query = query.eq(column, value); return filter; },
            or(filters) { query = query.or(filters); return filter; },
            order(column, options) { query = query.order(column, options); return filter; },
            async limit(count) {
              const { data, error } = await query.limit(count);
              return { data, error };
            },
          };
          return filter;
        },
      };
    },
  };
}
