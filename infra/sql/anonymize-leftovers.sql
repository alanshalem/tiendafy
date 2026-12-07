-- Lo que quedó SIN anonimizar en una copia de producción, tabla por tabla
-- ("tabla|filas con datos reales"). Lo corre infra/refresh-staging.sh después
-- de infra/sql/anonymize-staging.sql y frena si alguna fila da distinto de 0.
--
-- Cada condición es la negación de lo que deja el anonimizador, a prueba de
-- NULL (IS DISTINCT FROM / IS NOT NULL): una fila que el UPDATE no tocó, por
-- ejemplo un cliente sin email ni teléfono, cuenta. La guarda
-- infra/tests/anonymize-db.test.sh verifica que cada tabla de
-- infra/tests/anonymize-pii.list esté acá y que su condición vea los datos
-- reales antes de anonimizar.
--
--   psql -tA -F '|' -f anonymize-leftovers.sql

SELECT 'customers', count(*) FROM customers
WHERE name IS DISTINCT FROM 'Cliente de prueba' OR email IS NULL OR email NOT LIKE '%@example.invalid'
   OR phone IS NOT NULL OR address IS NOT NULL OR notes IS NOT NULL OR password_hash IS NOT NULL
   OR google_subject IS NOT NULL
UNION ALL SELECT 'customer_addresses', count(*) FROM customer_addresses
WHERE label IS NOT NULL OR name IS DISTINCT FROM 'Cliente' OR last_name IS NOT NULL OR phone IS NOT NULL
   OR doc_number IS NOT NULL OR street IS DISTINCT FROM 'Calle de prueba' OR street_number IS DISTINCT FROM '123'
   OR apartment IS NOT NULL OR city IS DISTINCT FROM 'Ciudad de prueba' OR province IS NOT NULL
   OR postal_code IS DISTINCT FROM '0000'
UNION ALL SELECT 'orders', count(*) FROM orders
WHERE buyer_name IS DISTINCT FROM 'Comprador de prueba' OR buyer_email NOT LIKE '%@example.invalid'
   OR buyer_phone IS NOT NULL OR doc_number IS NOT NULL OR shipping_address IS DISTINCT FROM 'Dirección de prueba 123'
   OR notes IS NOT NULL OR review_note IS NOT NULL OR tracking IS NOT NULL OR cancel_reason IS NOT NULL
UNION ALL SELECT 'checkout_sessions', count(*) FROM checkout_sessions
WHERE buyer_name IS DISTINCT FROM 'Comprador' OR buyer_last_name IS DISTINCT FROM 'De prueba'
   OR email IS NULL OR email NOT LIKE '%@example.invalid' OR phone IS NOT NULL OR doc_number IS NOT NULL
   OR shipping_address IS DISTINCT FROM 'Dirección de prueba 123' OR notes IS NOT NULL
UNION ALL SELECT 'fiscal_documents', count(*) FROM fiscal_documents
WHERE doc_tipo IS DISTINCT FROM 99 OR doc_nro IS DISTINCT FROM '0' OR request_payload IS NOT NULL
   OR response_payload IS NOT NULL
UNION ALL SELECT 'quotes', count(*) FROM quotes
WHERE customer_name IS DISTINCT FROM 'Cliente de prueba' OR customer_email NOT LIKE '%@example.invalid'
   OR notes IS NOT NULL OR rejection_reason IS NOT NULL
UNION ALL SELECT 'contact_messages', count(*) FROM contact_messages
WHERE name IS DISTINCT FROM 'Consulta de prueba' OR email NOT LIKE '%@example.invalid'
   OR body IS DISTINCT FROM '[contenido reemplazado al anonimizar]'
UNION ALL SELECT 'support_conversations', count(*) FROM support_conversations
WHERE customer_email NOT LIKE '%@example.invalid'
UNION ALL SELECT 'support_messages', count(*) FROM support_messages
WHERE author_name IS DISTINCT FROM 'Usuario de prueba' OR body IS DISTINCT FROM '[contenido reemplazado al anonimizar]'
   OR attachment_key IS NOT NULL OR attachment_name IS NOT NULL
UNION ALL SELECT 'inbox_replies', count(*) FROM inbox_replies
WHERE author_name IS DISTINCT FROM 'Usuario de prueba' OR body IS DISTINCT FROM '[contenido reemplazado al anonimizar]'
UNION ALL SELECT 'inbox_thread_states', count(*) FROM inbox_thread_states
WHERE title IS NOT NULL AND title <> 'Hilo de prueba'
UNION ALL SELECT 'meli_orders', count(*) FROM meli_orders
WHERE buyer_nickname IS DISTINCT FROM 'Comprador de prueba'
UNION ALL SELECT 'receipts', count(*) FROM receipts
WHERE party_name IS DISTINCT FROM 'Tercero de prueba' OR notes IS NOT NULL OR void_reason IS NOT NULL
UNION ALL SELECT 'suppliers', count(*) FROM suppliers
WHERE name IS DISTINCT FROM 'Proveedor de prueba' OR tax_id IS NOT NULL OR email NOT LIKE '%@example.invalid'
   OR phone IS NOT NULL OR address IS NOT NULL OR notes IS NOT NULL
UNION ALL SELECT 'purchase_orders', count(*) FROM purchase_orders
WHERE supplier_name IS DISTINCT FROM 'Proveedor de prueba' OR supplier_tax_id IS NOT NULL OR notes IS NOT NULL
UNION ALL SELECT 'payway_payment_attempts', count(*) FROM payway_payment_attempts
WHERE card_bin IS NOT NULL OR card_last_four IS NOT NULL
UNION ALL SELECT 'andreani_shipments', count(*) FROM andreani_shipments
WHERE tracking_number NOT LIKE 'PRUEBA-%' OR all_tracking_numbers IS NOT NULL OR label_url IS NOT NULL
UNION ALL SELECT 'zipnova_shipments', count(*) FROM zipnova_shipments
WHERE carrier_tracking_id IS NOT NULL OR tracking_url IS NOT NULL
UNION ALL SELECT 'shipment_claims', count(*) FROM shipment_claims
WHERE note IS NOT NULL
UNION ALL SELECT 'newsletter_subscribers', count(*) FROM newsletter_subscribers
WHERE email NOT LIKE '%@example.invalid' OR confirm_token_hash IS NOT NULL
UNION ALL SELECT 'campaign_recipients', count(*) FROM campaign_recipients
WHERE email NOT LIKE '%@example.invalid'
UNION ALL SELECT 'stock_alert_subscriptions', count(*) FROM stock_alert_subscriptions
WHERE email NOT LIKE '%@example.invalid'
UNION ALL SELECT 'product_reviews', count(*) FROM product_reviews
WHERE author_name IS DISTINCT FROM 'Comprador de prueba' OR buyer_email NOT LIKE '%@example.invalid'
UNION ALL SELECT 'users', count(*) FROM users
WHERE password_hash IS NOT NULL OR phone_number IS NOT NULL OR two_factor_enabled
UNION ALL SELECT 'tracking_settings', count(*) FROM tracking_settings
WHERE enabled OR ga4id IS NOT NULL OR google_ads_id IS NOT NULL OR meta_pixel_id IS NOT NULL OR clarity_id IS NOT NULL
-- Las que se borran enteras: cualquier fila es un resto.
UNION ALL SELECT 'mp_connections', count(*) FROM mp_connections
UNION ALL SELECT 'payway_connections', count(*) FROM payway_connections
UNION ALL SELECT 'meli_connections', count(*) FROM meli_connections
UNION ALL SELECT 'meta_ads_connections', count(*) FROM meta_ads_connections
UNION ALL SELECT 'social_accounts', count(*) FROM social_accounts
UNION ALL SELECT 'whatsapp_connections', count(*) FROM whatsapp_connections
UNION ALL SELECT 'fiscal_certificates', count(*) FROM fiscal_certificates
UNION ALL SELECT 'fiscal_access_tokens', count(*) FROM fiscal_access_tokens
UNION ALL SELECT 'correo_argentino_configs', count(*) FROM correo_argentino_configs
UNION ALL SELECT 'andreani_configs', count(*) FROM andreani_configs
UNION ALL SELECT 'zipnova_configs', count(*) FROM zipnova_configs
UNION ALL SELECT 'ai_provider_credentials', count(*) FROM ai_provider_credentials
UNION ALL SELECT 'platform_settings', count(*) FROM platform_settings
UNION ALL SELECT 'customer_sessions', count(*) FROM customer_sessions
UNION ALL SELECT 'customer_tokens', count(*) FROM customer_tokens
UNION ALL SELECT 'user_logins', count(*) FROM user_logins
UNION ALL SELECT 'user_tokens', count(*) FROM user_tokens
UNION ALL SELECT 'payment_webhook_events', count(*) FROM payment_webhook_events
UNION ALL SELECT 'fiscal_emission_jobs', count(*) FROM fiscal_emission_jobs
UNION ALL SELECT 'meli_notifications', count(*) FROM meli_notifications
UNION ALL SELECT 'notification_events', count(*) FROM notification_events
UNION ALL SELECT 'email_suppressions', count(*) FROM email_suppressions;
