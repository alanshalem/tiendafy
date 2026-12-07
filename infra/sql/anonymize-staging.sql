-- Anonimiza una copia de producción para poder usarla en staging.
--
-- Se corre SIEMPRE sobre la base de staging, nunca sobre la de producción. El
-- script empieza abortando si detecta que lo están corriendo donde no va.
--
-- Qué hace, en orden de importancia:
--  1. Borra las credenciales de terceros. Fueron cifradas con las claves de
--     producción, así que en staging no se pueden ni descifrar — pero además
--     no queremos que un ambiente de prueba tenga con qué cobrar o facturar
--     de verdad si alguien copia esas claves por error.
--  2. Reemplaza los datos de contacto de los compradores por valores falsos
--     con dominio .invalid, que por norma no existe: aunque algo mande un
--     email, no puede llegarle a una persona.
--  3. Vacía sesiones y tokens: nadie sigue logueado en staging con una sesión
--     de producción.
--
-- Los usuarios del panel conservan su email y sus tiendas (son del propio equipo)
-- pero pierden la contraseña y las sesiones (paso 3): quien entra a staging usa
-- "Olvidé mi contraseña" (ver docs/despliegue.md). El catálogo no se toca: sin
-- catálogo real, staging no sirve para probar lo que importa.

\set ON_ERROR_STOP on

DO $$
BEGIN
    IF current_setting('tiendafy.allow_anonymize', true) IS DISTINCT FROM 'yes' THEN
        RAISE EXCEPTION
            'Falta la confirmación explícita. Correr con: psql -v ON_ERROR_STOP=1 -c "SET tiendafy.allow_anonymize = ''yes''" -f anonymize-staging.sql';
    END IF;
END $$;

BEGIN;

-- 1) Credenciales e integraciones: fuera.
DELETE FROM mp_connections;
DELETE FROM payway_connections;
DELETE FROM meli_connections;
DELETE FROM meta_ads_connections;
DELETE FROM social_accounts;
DELETE FROM whatsapp_connections;
DELETE FROM fiscal_certificates;
DELETE FROM fiscal_access_tokens;
DELETE FROM correo_argentino_configs;
DELETE FROM andreani_configs;
DELETE FROM zipnova_configs;
-- Claves de IA por tienda (cifradas con las claves de producción).
DELETE FROM ai_provider_credentials;
-- Sobreescrituras de /plataforma (2FA, AI_DISABLED, OAuth, Resend…): fuera, para
-- que en staging mande el Environment y no una palanca copiada de producción.
DELETE FROM platform_settings;
-- Píxeles de analítica/ads: apagados y sin IDs, para no disparar conversiones
-- de producción desde staging.
UPDATE tracking_settings SET
    enabled = false,
    ga4id = NULL,
    google_ads_id = NULL,
    meta_pixel_id = NULL,
    clarity_id = NULL;

-- 2) Datos de contacto de compradores y de terceros. Cada UPDATE va SIN
-- WHERE, a TODAS las filas: un cliente cargado a mano puede tener nombre y
-- ningún email ni teléfono, y no por eso deja de ser un dato personal. Las
-- columnas NOT NULL reciben un valor falso; las demás, NULL (o el falso solo
-- donde había algo, con un CASE).
UPDATE customers SET
    name = 'Cliente de prueba',
    email = 'cliente-' || left(md5(id::text), 8) || '@example.invalid',
    phone = NULL,
    address = NULL,
    notes = NULL,
    -- Nadie tiene que poder entrar a staging con una contraseña de producción.
    password_hash = NULL,
    google_subject = NULL;

UPDATE orders SET
    buyer_name = 'Comprador de prueba',
    buyer_email = 'comprador-' || left(md5(id::text), 8) || '@example.invalid',
    buyer_phone = NULL,
    -- DNI/CUIT: el real (filas viejas) o cifrado con las claves de producción,
    -- que en staging no se puede leer (y la factura saldría con basura).
    doc_number = NULL,
    shipping_address = 'Dirección de prueba 123',
    -- La nota del comprador puede traer teléfonos, horarios y domicilios.
    notes = NULL,
    -- La nota "para revisar", el número de seguimiento y el motivo de la
    -- cancelación (texto libre del equipo, que suele nombrar al comprador).
    review_note = NULL,
    tracking = NULL,
    cancel_reason = NULL;

UPDATE checkout_sessions SET
    buyer_name = 'Comprador',
    buyer_last_name = 'De prueba',
    email = 'checkout-' || left(md5(id::text), 8) || '@example.invalid',
    phone = NULL,
    doc_number = NULL,
    shipping_address = 'Dirección de prueba 123',
    notes = NULL;

-- Direcciones guardadas del comprador (su libreta): nombre, teléfono, DNI y
-- domicilio, cifrados con las claves de producción (en staging no se pueden
-- leer). name, street, street_number, city y postal_code son NOT NULL.
UPDATE customer_addresses SET
    label = NULL,
    name = 'Cliente',
    last_name = NULL,
    phone = NULL,
    doc_number = NULL,
    street = 'Calle de prueba',
    street_number = '123',
    apartment = NULL,
    city = 'Ciudad de prueba',
    province = NULL,
    postal_code = '0000';

-- "Avisame cuando ingrese": el email del comprador que pidió el aviso.
UPDATE stock_alert_subscriptions SET
    email = 'alerta-' || left(md5(id::text), 8) || '@example.invalid';

-- Reseñas: el nombre visible y el email privado del comprador (el texto de la
-- reseña es público por diseño y no se toca).
UPDATE product_reviews SET
    author_name = 'Comprador de prueba',
    buyer_email = 'resena-' || left(md5(id::text), 8) || '@example.invalid';

-- Chat posventa y bandeja unificada: el nombre, el texto de los mensajes y
-- los adjuntos (la clave apunta al bucket privado de producción).
UPDATE support_messages SET
    author_name = 'Usuario de prueba',
    body = '[contenido reemplazado al anonimizar]',
    attachment_key = NULL,
    attachment_name = NULL,
    attachment_content_type = NULL;

UPDATE inbox_replies SET
    author_name = 'Usuario de prueba',
    body = '[contenido reemplazado al anonimizar]';

-- El asunto del hilo de la bandeja suele repetir el nombre o el mensaje.
UPDATE inbox_thread_states SET
    title = CASE WHEN title IS NULL THEN NULL ELSE 'Hilo de prueba' END;

-- Mercado Libre: el apodo público del comprador.
UPDATE meli_orders SET
    buyer_nickname = 'Comprador de prueba';

-- Recibos: a nombre de quién salió el comprobante y las notas.
UPDATE receipts SET
    party_name = 'Tercero de prueba',
    notes = NULL,
    void_reason = NULL;

-- Proveedores: nombre, CUIT, email, teléfono y domicilio del tercero.
UPDATE suppliers SET
    name = 'Proveedor de prueba',
    tax_id = NULL,
    email = CASE WHEN email IS NULL THEN NULL ELSE 'proveedor-' || left(md5(id::text), 8) || '@example.invalid' END,
    phone = NULL,
    address = NULL,
    notes = NULL;

-- Órdenes de compra: copian el nombre y el CUIT del proveedor.
UPDATE purchase_orders SET
    supplier_name = 'Proveedor de prueba',
    supplier_tax_id = NULL,
    notes = NULL;

-- Intentos de pago de Payway: el BIN y los últimos 4 de la tarjeta.
UPDATE payway_payment_attempts SET
    card_bin = NULL,
    card_last_four = NULL;

-- Números de seguimiento de los envíos (Andreani y Zipnova) y la etiqueta.
-- tracking_number de Andreani es NOT NULL.
UPDATE andreani_shipments SET
    tracking_number = 'PRUEBA-' || left(md5(id::text), 10),
    all_tracking_numbers = NULL,
    label_url = NULL;
UPDATE zipnova_shipments SET
    carrier_tracking_id = NULL,
    tracking_url = NULL;

-- Reclamos al correo: la nota suele traer datos del comprador.
UPDATE shipment_claims SET
    note = NULL;

-- Comprobantes fiscales: el documento del receptor y el SOAP crudo van
-- cifrados con las claves de producción (Fiscal.PII.v1); en staging no se
-- pueden leer y el número no se puede interpretar. Quedan a consumidor final.
UPDATE fiscal_documents SET
    doc_tipo = 99,
    doc_nro = '0',
    request_payload = NULL,
    response_payload = NULL;

-- Presupuestos: a quién se le mandó, las notas y el motivo del rechazo.
UPDATE quotes SET
    customer_name = 'Cliente de prueba',
    customer_email = CASE WHEN customer_email IS NULL THEN NULL
        ELSE 'presupuesto-' || left(md5(id::text), 8) || '@example.invalid' END,
    notes = NULL,
    rejection_reason = NULL;

UPDATE contact_messages SET
    name = 'Consulta de prueba',
    email = 'contacto-' || left(md5(id::text), 8) || '@example.invalid',
    body = '[contenido reemplazado al anonimizar]';

UPDATE support_conversations SET
    customer_email = 'soporte-' || left(md5(id::text), 8) || '@example.invalid';

UPDATE newsletter_subscribers SET
    email = 'suscriptor-' || left(md5(id::text), 8) || '@example.invalid',
    confirm_token_hash = NULL;

UPDATE campaign_recipients SET
    email = 'destinatario-' || left(md5(id::text), 8) || '@example.invalid';

-- Lista de rebotes: son emails reales que no aportan nada en staging.
DELETE FROM email_suppressions;

-- 3) Sesiones y tokens de compradores.
DELETE FROM customer_sessions;
DELETE FROM customer_tokens;

-- 3b) Usuarios del panel: una copia de producción no puede dejar entrar a staging
--    con las contraseñas de producción. Sin hash no hay contraseña que valga;
--    cambiar el security_stamp invalida las cookies de sesión que ya existan
--    (la API las revalida contra él) y los logins externos (Google) y tokens
--    de recuperación viejos se borran.
UPDATE users SET
    password_hash = NULL,
    security_stamp = gen_random_uuid()::text,
    concurrency_stamp = gen_random_uuid()::text,
    two_factor_enabled = false,
    access_failed_count = 0,
    lockout_end = NULL,
    -- El teléfono de recuperación del 2FA del panel.
    phone_number = NULL;
DELETE FROM user_logins;
DELETE FROM user_tokens;

-- 4) Colas y webhooks pendientes: si quedan, staging intenta procesar trabajo
--    de producción (facturar, avisar, despachar) contra servicios de prueba.
DELETE FROM payment_webhook_events;
DELETE FROM fiscal_emission_jobs;
DELETE FROM meli_notifications;
DELETE FROM notification_events;

COMMIT;

\echo 'Listo: la copia quedó anonimizada.'
