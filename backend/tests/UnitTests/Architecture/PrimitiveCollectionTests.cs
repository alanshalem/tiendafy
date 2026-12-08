using System.Collections;
using Microsoft.EntityFrameworkCore;

namespace UnitTests.Architecture;

/// <summary>
/// Las listas que se guardan como array de Postgres (`uuid[]`, `text[]`,
/// `integer[]`) tienen que estar mapeadas como colección primitiva.
///
/// Desde EF Core 11, `Property&lt;List&lt;T&gt;&gt;(...)` configura una columna escalar:
/// ya no se promueve sola a colección primitiva. La base y las migraciones no
/// cambian, pero las consultas sobre la lista (`Contains`, `Any`) dejan de
/// traducirse a SQL y el endpoint responde 500. Pasó con el filtro de categorías
/// del catálogo al subir a .NET 11; el arreglo es `PrimitiveCollection(...)`.
///
/// No necesita base: construir el modelo de EF es offline.
/// </summary>
public sealed class PrimitiveCollectionTests
{
    private static bool IsListLike(Type type) =>
        type != typeof(string) && type != typeof(byte[]) && typeof(IEnumerable).IsAssignableFrom(type);

    [Fact]
    public void Toda_lista_mapeada_a_una_columna_es_coleccion_primitiva()
    {
        var escalares = new List<string>();
        var revisadas = 0;

        foreach (var contextType in TenantQueryFilterTests.ContextTypes())
        {
            using var context = TenantQueryFilterTests.Instantiate(contextType);

            foreach (var entity in context.Model.GetEntityTypes())
            {
                foreach (var property in entity.GetDeclaredProperties().Where(p => IsListLike(p.ClrType)))
                {
                    revisadas++;
                    if (!property.IsPrimitiveCollection)
                        escalares.Add($"{contextType.Name}.{entity.DisplayName()}.{property.Name}");
                }
            }
        }

        Assert.True(escalares.Count == 0,
            "Estas listas están mapeadas como columna escalar: LINQ no puede consultar sus elementos "
            + "(Contains/Any fallan al traducirse). Configuralas con PrimitiveCollection(...), no con Property(...):\n  "
            + string.Join("\n  ", escalares));

        // Si la reflexión deja de encontrar las listas, el test pasa sin revisar nada:
        // hoy son nueve (categorías, opciones, sinónimos, cuotas, etiquetas, fotos…).
        Assert.True(revisadas >= 9, $"Se esperaban las listas del catálogo, pagos, clientes y reseñas; se encontraron {revisadas}.");
    }
}
