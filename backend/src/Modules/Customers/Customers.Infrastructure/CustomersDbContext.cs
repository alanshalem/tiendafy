using Microsoft.AspNetCore.DataProtection;
using Microsoft.EntityFrameworkCore;
using Microsoft.EntityFrameworkCore.Storage.ValueConversion;
using SharedKernel.Abstractions;

namespace Customers.Infrastructure;

public sealed class CustomersDbContext : DbContext
{
    // Filtro multi-tenant global, cerrado por defecto: sin tienda en el scope,
    // las entidades con TenantId no devuelven filas. Lo que recorre varias
    // tiendas (workers, endpoints de plataforma, backfills) lo pide explícito
    // con IgnoreQueryFilters() y su propio filtro, o fija la tienda en el scope
    // (TenantContextHolder). La tienda se lee en cada consulta, no al construir.
    private readonly ITenantContext? _tenant;
    private bool FilterByTenant => _tenant?.HasTenant == true;
    private Guid TenantGuid => FilterByTenant ? _tenant!.TenantId.Value : default;

    public CustomersDbContext(DbContextOptions<CustomersDbContext> options, ITenantContext? tenant = null) : base(options)
    {
        _tenant = tenant;
    }

    // Cifrado de PII en reposo. Lo setea el host (Program) antes de migrar/servir.
    // Null (ej. design-time de migraciones) → columnas en claro, sin romper el schema.
    private static IDataProtector? _piiProtector;
    public static void UsePii(IDataProtectionProvider provider) =>
        _piiProtector = provider.CreateProtector("Customers.PII.v1");

    private static string? Encrypt(string? v) =>
        v is null || _piiProtector is null ? v : _piiProtector.Protect(v);

    private static string? Decrypt(string? v)
    {
        if (v is null || _piiProtector is null) return v;
        try { return _piiProtector.Unprotect(v); }
        catch { return v; } // fila vieja en claro (pre-cifrado): la devolvemos tal cual
    }

    public DbSet<Customer> Customers => Set<Customer>();
    public DbSet<CustomerSession> CustomerSessions => Set<CustomerSession>();
    public DbSet<CustomerFavorite> CustomerFavorites => Set<CustomerFavorite>();
    public DbSet<ContactMessage> ContactMessages => Set<ContactMessage>();
    public DbSet<CustomerToken> CustomerTokens => Set<CustomerToken>();
    public DbSet<NewsletterSubscriber> NewsletterSubscribers => Set<NewsletterSubscriber>();
    public DbSet<CustomerAddress> CustomerAddresses => Set<CustomerAddress>();
    public DbSet<StockAlertSubscription> StockAlerts => Set<StockAlertSubscription>();

    protected override void OnModelCreating(ModelBuilder modelBuilder)
    {
        var c = modelBuilder.Entity<Customer>();
        c.ToTable("customers");
        c.HasKey(x => x.Id);
        c.Property(x => x.Id).ValueGeneratedNever();
        c.HasIndex(x => new { x.TenantId, x.CreatedAtUtc });
        // Email único por tienda entre cuentas de comprador (login).
        c.HasIndex(x => new { x.TenantId, x.Email });
        c.Property(x => x.Name).HasMaxLength(120).IsRequired();
        c.Property(x => x.Email).HasMaxLength(200);
        // PII cifrada en reposo: el ciphertext es más largo y opaco → columnas `text`,
        // sin índice (no se consultan). Email queda en claro porque es clave de login.
        var pii = new ValueConverter<string?, string?>(v => Encrypt(v), v => Decrypt(v));
        c.Property(x => x.Phone).HasConversion(pii);
        c.Property(x => x.Address).HasConversion(pii);
        c.Property(x => x.Notes).HasMaxLength(2000);
        c.Property(x => x.PasswordHash).HasMaxLength(400);
        c.Property(x => x.GoogleSubject).HasMaxLength(100);
        // text[]: filtrar por etiqueta es un `= ANY(tags)` en la base, sin tabla aparte.
        c.PrimitiveCollection(x => x.Tags).HasColumnType("text[]").HasDefaultValueSql("'{}'::text[]");
        c.Property(x => x.OrdersCount).HasDefaultValue(0);
        c.Property(x => x.TotalSpentMinor).HasDefaultValue(0L);
        c.Property(x => x.FailedLoginCount).HasDefaultValue(0);

        var s = modelBuilder.Entity<CustomerSession>();
        s.ToTable("customer_sessions");
        s.HasKey(x => x.Id);
        s.Property(x => x.Id).ValueGeneratedNever();
        // El hash del token (64 hex), nunca el token: ver ShopperTokenHash.
        s.HasIndex(x => x.TokenHash).IsUnique();
        s.Property(x => x.TokenHash).HasMaxLength(120).IsRequired();

        var f = modelBuilder.Entity<CustomerFavorite>();
        f.ToTable("customer_favorites");
        f.HasKey(x => x.Id);
        f.Property(x => x.Id).ValueGeneratedNever();
        f.HasIndex(x => new { x.CustomerId, x.ProductId }).IsUnique();

        var t = modelBuilder.Entity<CustomerToken>();
        t.ToTable("customer_tokens");
        t.HasKey(x => x.Id);
        t.Property(x => x.Id).ValueGeneratedNever();
        t.HasIndex(x => x.TokenHash).IsUnique();
        t.Property(x => x.TokenHash).HasMaxLength(120).IsRequired();
        t.Property(x => x.Purpose).HasMaxLength(20).IsRequired();

        var cm = modelBuilder.Entity<ContactMessage>();
        cm.ToTable("contact_messages");
        cm.HasKey(x => x.Id);
        cm.Property(x => x.Id).ValueGeneratedNever();
        cm.HasIndex(x => new { x.TenantId, x.CreatedAtUtc });
        cm.Property(x => x.Name).HasMaxLength(120).IsRequired();
        cm.Property(x => x.Email).HasMaxLength(200).IsRequired();
        cm.Property(x => x.Body).HasMaxLength(4000).IsRequired();
        cm.Property(x => x.Kind).HasMaxLength(20).HasDefaultValue(ContactMessage.KindContact);
        cm.Property(x => x.Reference).HasMaxLength(30);
        cm.Property(x => x.OrderRef).HasMaxLength(60);

        var ns = modelBuilder.Entity<NewsletterSubscriber>();
        ns.ToTable("newsletter_subscribers");
        ns.HasKey(x => x.Id);
        ns.Property(x => x.Id).ValueGeneratedNever();
        ns.Property(x => x.Email).HasMaxLength(200).IsRequired();
        ns.Property(x => x.Source).HasMaxLength(20).IsRequired();
        // Único por tienda: suscribirse dos veces no crea dos filas ni manda dos veces.
        ns.HasIndex(x => new { x.TenantId, x.Email }).IsUnique();
        // El link de confirmación se busca por el hash de su token.
        ns.Property(x => x.ConfirmTokenHash).HasMaxLength(120);
        ns.HasIndex(x => x.ConfirmTokenHash).IsUnique().HasFilter("confirm_token_hash IS NOT NULL");

        // Direcciones guardadas: todo lo que ubica a la persona va cifrado (text,
        // sin índice); la etiqueta y el "predeterminada" quedan en claro.
        var ad = modelBuilder.Entity<CustomerAddress>();
        ad.ToTable("customer_addresses");
        ad.HasKey(x => x.Id);
        ad.Property(x => x.Id).ValueGeneratedNever();
        ad.HasIndex(x => new { x.TenantId, x.CustomerId });
        ad.Property(x => x.Label).HasMaxLength(40);
        foreach (var field in new[]
        {
            nameof(CustomerAddress.Name), nameof(CustomerAddress.LastName), nameof(CustomerAddress.Phone),
            nameof(CustomerAddress.DocNumber), nameof(CustomerAddress.Street), nameof(CustomerAddress.StreetNumber),
            nameof(CustomerAddress.Apartment), nameof(CustomerAddress.City), nameof(CustomerAddress.Province),
            nameof(CustomerAddress.PostalCode),
        })
            ad.Property<string?>(field).HasConversion(pii);
        // "Avisame cuando ingrese": una pendiente por variante y email (pedirlo
        // dos veces no manda dos avisos); las ya avisadas quedan como historia.
        var sa = modelBuilder.Entity<StockAlertSubscription>();
        sa.ToTable("stock_alert_subscriptions");
        sa.HasKey(x => x.Id);
        sa.Property(x => x.Id).ValueGeneratedNever();
        sa.Property(x => x.Email).HasMaxLength(200).IsRequired();
        sa.HasIndex(x => new { x.TenantId, x.VariantId, x.Email })
            .IsUnique()
            .HasFilter("notified_at_utc IS NULL AND cancelled_at_utc IS NULL");
        // El worker y la demanda del panel: las pendientes de cada tienda.
        sa.HasIndex(x => new { x.TenantId, x.NotifiedAtUtc, x.CancelledAtUtc });
        sa.HasIndex(x => new { x.TenantId, x.ProductId });

        // Filtro multi-tenant global en todas las entidades tenant-scoped.
        c.HasQueryFilter(x => FilterByTenant && x.TenantId == TenantGuid);
        s.HasQueryFilter(x => FilterByTenant && x.TenantId == TenantGuid);
        f.HasQueryFilter(x => FilterByTenant && x.TenantId == TenantGuid);
        t.HasQueryFilter(x => FilterByTenant && x.TenantId == TenantGuid);
        cm.HasQueryFilter(x => FilterByTenant && x.TenantId == TenantGuid);
        ns.HasQueryFilter(x => FilterByTenant && x.TenantId == TenantGuid);
        ad.HasQueryFilter(x => FilterByTenant && x.TenantId == TenantGuid);
        sa.HasQueryFilter(x => FilterByTenant && x.TenantId == TenantGuid);
    }
}
