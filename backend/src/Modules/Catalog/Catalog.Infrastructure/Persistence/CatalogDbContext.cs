using Catalog.Core.Domain;
using Microsoft.EntityFrameworkCore;
using SharedKernel.Abstractions;
using SharedKernel.Common;

namespace Catalog.Infrastructure.Persistence;

public sealed class CatalogDbContext : DbContext, IUnitOfWork
{
    // Filtro multi-tenant global, cerrado por defecto: sin tienda en el scope,
    // las entidades con TenantId no devuelven filas. Lo que recorre varias
    // tiendas (workers, endpoints de plataforma, backfills) lo pide explícito
    // con IgnoreQueryFilters() y su propio filtro, o fija la tienda en el scope
    // (TenantContextHolder). La tienda se lee en cada consulta, no al construir.
    private readonly ITenantContext? _tenant;
    private bool FilterByTenant => _tenant?.HasTenant == true;
    private TenantId CurrentTenant => FilterByTenant ? _tenant!.TenantId : default;

    public CatalogDbContext(DbContextOptions<CatalogDbContext> options, ITenantContext? tenant = null) : base(options)
    {
        _tenant = tenant;
    }

    public DbSet<Product> Products => Set<Product>();
    public DbSet<Category> Categories => Set<Category>();
    public DbSet<KitComponent> KitComponents => Set<KitComponent>();
    public DbSet<SpecDefinition> SpecDefinitions => Set<SpecDefinition>();
    public DbSet<PriceList> PriceLists => Set<PriceList>();
    public DbSet<PriceListItem> PriceListItems => Set<PriceListItem>();
    public DbSet<SearchSettings> SearchSettings => Set<SearchSettings>();
    public DbSet<SearchQueryStat> SearchQueries => Set<SearchQueryStat>();

    protected override void OnModelCreating(ModelBuilder modelBuilder)
    {
        // Búsqueda sin tildes (ver ProductTextSearch). La extensión es de la base
        // entera; la declara el catálogo porque es quien la usa.
        modelBuilder.HasPostgresExtension("unaccent");

        modelBuilder.ApplyConfigurationsFromAssembly(typeof(CatalogDbContext).Assembly);
        // Filtro multi-tenant global (las configs viven en clases aparte sin acceso
        // al contexto, así que se agrega acá tras aplicarlas).
        modelBuilder.Entity<Product>().HasQueryFilter(p => FilterByTenant && p.TenantId == CurrentTenant);
        modelBuilder.Entity<Category>().HasQueryFilter(c => FilterByTenant && c.TenantId == CurrentTenant);

        var kit = modelBuilder.Entity<KitComponent>();
        var spec = modelBuilder.Entity<SpecDefinition>();
        spec.ToTable("spec_definitions");
        spec.HasKey(d => d.Id);
        spec.Property(d => d.Id).ValueGeneratedNever();
        spec.Property(d => d.TenantId).HasConversion(id => id.Value, v => TenantId.From(v));
        spec.HasQueryFilter(d => FilterByTenant && d.TenantId == CurrentTenant);
        spec.Property(d => d.Name).HasMaxLength(60).IsRequired();
        spec.Property(d => d.Key).HasMaxLength(80).IsRequired();
        spec.Property(d => d.Unit).HasMaxLength(12);
        spec.Property(d => d.MeliAttributeId).HasMaxLength(40);
        spec.Property(d => d.Type).HasConversion<string>().HasMaxLength(20);
        // La clave identifica al campo en filtros y links: única por tienda.
        spec.HasIndex(d => new { d.TenantId, d.Key }).IsUnique();
        spec.PrimitiveCollection<List<string>>("_options").HasColumnName("options");
        spec.Ignore(d => d.Options);
        spec.PrimitiveCollection<List<Guid>>("_categoryIds").HasColumnName("category_ids");
        spec.Ignore(d => d.CategoryIds);

        kit.ToTable("kit_components");
        kit.HasKey(k => k.Id);
        kit.Property(k => k.Id).ValueGeneratedNever();
        kit.HasQueryFilter(k => FilterByTenant && k.TenantId == CurrentTenant.Value);
        kit.HasIndex(k => new { k.TenantId, k.KitVariantId, k.ComponentVariantId }).IsUnique();

        var priceList = modelBuilder.Entity<PriceList>();
        priceList.ToTable("price_lists");
        priceList.HasKey(l => l.Id);
        priceList.Property(l => l.Id).ValueGeneratedNever();
        priceList.HasQueryFilter(l => FilterByTenant && l.TenantId == CurrentTenant);
        priceList.Property(l => l.TenantId).HasConversion(id => id.Value, v => TenantId.From(v));
        priceList.Property(l => l.Name).HasMaxLength(60).IsRequired();
        priceList.Property(l => l.Currency).HasMaxLength(3).IsRequired();
        priceList.Property(l => l.Rounding).HasMaxLength(10).IsRequired();
        priceList.Property(l => l.Notes).HasMaxLength(300);
        // El ajuste se guarda con dos decimales: "12,5%" es un caso real y
        // redondearlo a 13 mueve todos los precios de la lista.
        priceList.Property(l => l.AdjustmentPercent).HasPrecision(8, 2);
        priceList.HasIndex(l => new { l.TenantId, l.Active });

        var priceItem = modelBuilder.Entity<PriceListItem>();
        priceItem.ToTable("price_list_items");
        priceItem.HasKey(i => i.Id);
        priceItem.Property(i => i.Id).ValueGeneratedNever();
        priceItem.HasQueryFilter(i => FilterByTenant && i.TenantId == CurrentTenant);
        priceItem.Property(i => i.TenantId).HasConversion(id => id.Value, v => TenantId.From(v));
        // Un precio a mano por variante y lista: sin esto, dos guardados
        // simultáneos dejan dos filas y gana la que devuelva primero la base.
        priceItem.HasIndex(i => new { i.PriceListId, i.VariantId }).IsUnique();

        var search = modelBuilder.Entity<SearchSettings>();
        search.ToTable("search_settings");
        search.HasKey(s => s.TenantId);
        search.Property(s => s.TenantId).HasConversion(id => id.Value, v => TenantId.From(v));
        search.HasQueryFilter(s => FilterByTenant && s.TenantId == CurrentTenant);
        search.PrimitiveCollection<List<string>>("_synonymGroups").HasColumnName("synonym_groups");
        search.Ignore(s => s.SynonymGroups);

        var query = modelBuilder.Entity<SearchQueryStat>();
        query.ToTable("search_queries");
        query.HasKey(q => new { q.TenantId, q.Term });
        query.Property(q => q.TenantId).HasConversion(id => id.Value, v => TenantId.From(v));
        query.HasQueryFilter(q => FilterByTenant && q.TenantId == CurrentTenant);
        query.Property(q => q.Term).HasMaxLength(SearchQueryStat.MaxTermLength);
        // "Lo más buscado" de la tienda: ordena por cantidad dentro de cada tienda.
        query.HasIndex(q => new { q.TenantId, q.Count });
    }

    /// <summary>
    /// Toda escritura que toca un producto —él, sus variantes, imágenes,
    /// opciones o ficha— le marca la fecha de modificación. Va acá y no en
    /// cada método del dominio porque son decenas y alcanza con olvidarse uno;
    /// el sitemap la usa como lastmod para que Google vuelva a lo que cambió.
    /// </summary>
    public override Task<int> SaveChangesAsync(CancellationToken cancellationToken = default)
    {
        TouchChangedProducts();
        return base.SaveChangesAsync(cancellationToken);
    }

    public override int SaveChanges()
    {
        TouchChangedProducts();
        return base.SaveChanges();
    }

    private void TouchChangedProducts()
    {
        ChangeTracker.DetectChanges();
        var changed = ChangeTracker.Entries()
            .Where(e => e.State is EntityState.Added or EntityState.Modified or EntityState.Deleted)
            .ToList();
        if (changed.Count == 0) return;

        var touched = new HashSet<Guid>();
        foreach (var entry in changed)
        {
            if (entry.Entity is Product p) touched.Add(p.Id);
            // Variantes (entidad aparte) y lo que es del producto (owned): todos
            // llevan el id del producto en la columna product_id.
            else if (entry.Metadata.FindProperty("product_id") is { } fk && entry.Property(fk.Name).CurrentValue is Guid owner)
                touched.Add(owner);
        }
        if (touched.Count == 0) return;

        var now = DateTime.UtcNow;
        foreach (var entry in ChangeTracker.Entries<Product>())
        {
            if (entry.State != EntityState.Deleted && touched.Contains(entry.Entity.Id))
                entry.Property(p => p.UpdatedAtUtc).CurrentValue = now;
        }
    }

    Task IUnitOfWork.SaveChangesAsync(CancellationToken cancellationToken) =>
        SaveChangesAsync(cancellationToken);
}
