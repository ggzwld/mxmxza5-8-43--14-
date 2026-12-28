alter table public.books_invoices
  alter column tax_rate_percentage drop not null;

create or replace function public.save_books_scanned_sales_invoice(
  p_receipt_id uuid,
  p_invoice_number text,
  p_customer_name text,
  p_issue_date date,
  p_due_date date,
  p_currency_code char(3),
  p_subtotal numeric,
  p_tax_amount numeric,
  p_total_amount numeric,
  p_tax_rate_id uuid,
  p_tax_rate_percentage numeric,
  p_total_override boolean,
  p_total_override_reason text,
  p_date_not_on_receipt boolean,
  p_save_as_draft boolean
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  receipt public.books_receipts%rowtype;
  invoice_row public.books_invoices%rowtype;
  customer_id uuid;
  duplicate_invoice boolean;
  minor_units smallint;
  override_reason text;
  invoice_number_clean text := nullif(trim(coalesce(p_invoice_number, '')), '');
  customer_name_clean text := nullif(trim(coalesce(p_customer_name, '')), '');
  invoice_notes text;
begin
  select * into receipt
    from public.books_receipts
   where id = p_receipt_id
     and organization_id in (select public.user_books_organization_ids())
   for update;
  if not found then raise exception 'Document not found'; end if;
  if receipt.document_kind <> 'sales_invoice' or receipt.status not in ('pending', 'processing', 'failed', 'ready') then
    raise exception 'Scanned sales invoice is not available for editing';
  end if;
  if invoice_number_clean is null or customer_name_clean is null then
    raise exception 'Invoice number and customer are required';
  end if;
  if invoice_number_clean ~ '^(HOTEL|MENU|EVENT|TASK)-' then
    raise exception 'Use an invoice number that is not reserved by Books';
  end if;
  if p_issue_date is null or p_due_date is null or p_due_date < p_issue_date then
    raise exception 'Enter valid invoice and due dates';
  end if;
  if p_subtotal is null or p_subtotal <= 0 or coalesce(p_tax_amount, 0) < 0
     or p_total_amount is null or p_total_amount <= 0
     or coalesce(p_tax_rate_percentage, 0) < 0 or coalesce(p_tax_rate_percentage, 0) > 100 then
    raise exception 'Enter valid subtotal, tax, and one-off tax rate';
  end if;
  minor_units := public.checkout_currency_minor_units(p_currency_code);
  if minor_units is null then raise exception 'Currency is not supported'; end if;
  if abs(p_total_amount - p_subtotal - coalesce(p_tax_amount, 0)) > power(10::numeric, -minor_units) / 2 then
    raise exception 'Invoice total does not match subtotal and tax';
  end if;
  update public.books_receipts
     set status = 'ready', processing_token = null, retry_task_enqueued = false, next_attempt_at = null, error_message = null
   where id = receipt.id;

  override_reason := nullif(trim(coalesce(p_total_override_reason, '')), '');
  if coalesce(p_total_override, false) and override_reason is null then
    raise exception 'A reason is required to approve a document whose total differs from the document';
  end if;

  select contact.id into customer_id
    from public.books_contacts contact
   where contact.organization_id = receipt.organization_id
     and lower(contact.name) = lower(customer_name_clean)
     and contact.type in ('customer', 'both')
   order by contact.created_at
   limit 1;
  if customer_id is null then
    insert into public.books_contacts (organization_id, name, type)
    values (receipt.organization_id, customer_name_clean, 'customer')
    returning id into customer_id;
  end if;

  if receipt.invoice_id is not null then
    select * into invoice_row
      from public.books_invoices
     where id = receipt.invoice_id
       and organization_id = receipt.organization_id
       and scanned_receipt_id = receipt.id
       and status = 'draft'
     for update;
    if not found then raise exception 'The linked scanned invoice is no longer an editable draft'; end if;
  end if;

  select exists (
    select 1 from public.books_invoices
     where organization_id = receipt.organization_id
       and invoice_number = invoice_number_clean
       and id is distinct from invoice_row.id
  ) into duplicate_invoice;
  if duplicate_invoice then raise exception 'An invoice numbered % already exists', invoice_number_clean; end if;

  invoice_notes := array_to_string(array_remove(array[
    'Imported from a scanned sales invoice.',
    case when p_tax_rate_id is null and coalesce(p_tax_amount, 0) > 0 then 'Tax amount and any one-off rate are captured from this document; verify before filing.' end,
    case when coalesce(p_total_override, false) then 'Total differs from the scanned invoice: ' || override_reason || '.' end,
    case when coalesce(p_date_not_on_receipt, false) then 'Issue date was not on the scanned invoice.' end
  ], null), ' ');

  if invoice_row.id is null then
    insert into public.books_invoices (
      organization_id, contact_id, invoice_number, issue_date, due_date, currency_code,
      subtotal, tax_amount, tax_rate_id, tax_rate_percentage, status, notes,
      receipt_url, receipt_storage_key, scanned_receipt_id, scanned_tax_is_one_off
    ) values (
      receipt.organization_id, customer_id, invoice_number_clean, p_issue_date, p_due_date, p_currency_code,
      p_subtotal, coalesce(p_tax_amount, 0), p_tax_rate_id, p_tax_rate_percentage, 'draft', invoice_notes,
      receipt.receipt_url, receipt.storage_key, receipt.id, p_tax_rate_id is null and coalesce(p_tax_amount, 0) > 0
    ) returning * into invoice_row;
  else
    update public.books_invoices
       set contact_id = customer_id,
           invoice_number = invoice_number_clean,
           issue_date = p_issue_date,
           due_date = p_due_date,
           currency_code = p_currency_code,
           subtotal = p_subtotal,
           tax_amount = coalesce(p_tax_amount, 0),
           tax_rate_id = p_tax_rate_id,
           tax_rate_percentage = p_tax_rate_percentage,
           scanned_tax_is_one_off = p_tax_rate_id is null and coalesce(p_tax_amount, 0) > 0,
           notes = invoice_notes
     where id = invoice_row.id
     returning * into invoice_row;
  end if;

  if p_tax_rate_id is not null and abs(invoice_row.tax_amount - coalesce(p_tax_amount, 0)) > power(10::numeric, -minor_units) / 2 then
    raise exception 'The tax amount does not match the selected confirmed rate';
  end if;

  update public.books_invoice_lines
     set description = 'Invoice ' || invoice_number_clean,
         quantity = 1,
         unit_price = p_subtotal
   where invoice_id = invoice_row.id
     and organization_id = receipt.organization_id;
  if not found then
    insert into public.books_invoice_lines (invoice_id, organization_id, description, quantity, unit_price)
    values (invoice_row.id, receipt.organization_id, 'Invoice ' || invoice_number_clean, 1, p_subtotal);
  end if;

  if not coalesce(p_save_as_draft, false) then
    update public.books_invoices set status = 'sent' where id = invoice_row.id and organization_id = receipt.organization_id;
  end if;

  update public.books_receipts
     set invoice_id = invoice_row.id,
         status = case when coalesce(p_save_as_draft, false) then 'ready' else 'approved' end,
         vendor = customer_name_clean,
         receipt_date = p_issue_date,
         invoice_number = invoice_number_clean,
         due_date = p_due_date,
         currency_code = p_currency_code,
         subtotal_amount = p_subtotal,
         tax_amount = coalesce(p_tax_amount, 0),
         total_amount = p_total_amount,
         processing_token = null,
         retry_task_enqueued = false,
         next_attempt_at = null,
         error_message = null
   where id = receipt.id;

  return invoice_row.id;
end;
$$;

revoke all on function public.save_books_scanned_sales_invoice(uuid, text, text, date, date, char, numeric, numeric, numeric, uuid, numeric, boolean, text, boolean, boolean) from public, anon;
grant execute on function public.save_books_scanned_sales_invoice(uuid, text, text, date, date, char, numeric, numeric, numeric, uuid, numeric, boolean, text, boolean, boolean) to authenticated;

create or replace function public.retry_books_receipt(p_receipt_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  target_receipt public.books_receipts%rowtype;
  webhook_secret text;
begin
  select * into target_receipt
    from public.books_receipts as receipt
   where receipt.id = p_receipt_id
     and receipt.organization_id in (select public.user_books_organization_ids())
   for update;

  if not found then raise exception 'Document not found'; end if;
  if target_receipt.status <> 'failed' then raise exception 'Only failed documents can be retried'; end if;
  if exists (
    select 1 from public.books_receipts as duplicate
     where duplicate.organization_id = target_receipt.organization_id
       and duplicate.file_sha256 = target_receipt.file_sha256
       and duplicate.status <> 'failed'
       and duplicate.id <> target_receipt.id
  ) then
    raise exception 'A newer copy of this file is already in your documents';
  end if;

  update public.books_receipts
     set status = 'pending', error_message = null, processing_attempts = 0,
         dispatch_attempts = 1, retry_task_enqueued = false, next_attempt_at = now() + interval '5 minutes'
   where id = target_receipt.id;

  select decrypted_secret into webhook_secret
    from vault.decrypted_secrets
   where name = 'supabase_webhook_secret'
   limit 1;
  if webhook_secret is null or webhook_secret = '' then return; end if;

  begin
    perform net.http_post(
      url := 'https://us-central1-speshio.cloudfunctions.net/processReceipt',
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
        'X-Webhook-Secret', webhook_secret
      ),
      body := jsonb_build_object(
        'correlationId', gen_random_uuid()::text,
        'receiptId', target_receipt.id,
        'organizationId', target_receipt.organization_id
      ),
      timeout_milliseconds := 10000
    );
  exception when others then
    null;
  end;
end;
$$;

revoke all on function public.retry_books_receipt(uuid) from public, anon;
grant execute on function public.retry_books_receipt(uuid) to authenticated;
