using System.Net;
using System.Security.Claims;
using System.Text.Json;
using Identity.Infrastructure;
using Microsoft.AspNetCore.Authentication;
using Microsoft.AspNetCore.Authentication.Cookies;
using Microsoft.AspNetCore.Identity;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.Mvc.Testing.Handlers;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;

namespace IntegrationTests;

/// <summary>
/// El sello de seguridad en la cookie intermedia del segundo paso (la que
/// queda entre la contraseña y el código).
///
/// <para>
/// Desde .NET 11, Identity compara el sello de esa cookie con el de la base
/// antes de aceptar el código (<c>SignInManager.GetTwoFactorAuthenticationUserAsync</c>).
/// El login lo pone (<c>PanelTwoFactor.PendingPrincipalAsync</c>): sin él nadie
/// con la verificación activa podría entrar. Y con él, cambiar la contraseña
/// entre los dos pasos invalida el paso intermedio.
/// </para>
///
/// <para>
/// Algunas cookies se arman a mano, firmadas con la misma protección que usa
/// la API, para probar lo que el login nunca emite: una cookie de antes (sin
/// sello) o una con un sello que no es el de la base.
/// </para>
/// </summary>
[Collection("api")]
public sealed class PanelTwoFactorStampTests(ApiFactory factory)
{
    private const string Password = "Clave-larga-123";
    private const string NewPassword = "Otra-clave-larga-456";

    [Fact]
    public async Task Cambiar_la_contrasena_entre_los_dos_pasos_invalida_el_paso_intermedio()
    {
        var (email, id, key) = await UserWithTwoFactorAsync("sello-cambio");
        var client = NewClient(factory);
        var login = await client.PostAsJsonAsync("/api/v1/auth/login", new { email, password = Password });
        Assert.True((await login.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("twoFactorRequired").GetBoolean());

        await ChangePasswordAsync(factory.Services, id);

        var res = await client.PostAsJsonAsync("/api/v1/auth/login/2fa", new { code = TotpCodes.At(key, 1) });
        Assert.Equal(HttpStatusCode.Unauthorized, res.StatusCode);
        Assert.Equal("Auth.TwoFactorExpired", await TitleAsync(res));
        Assert.Equal(HttpStatusCode.Unauthorized, (await client.GetAsync("/api/v1/auth/me")).StatusCode);
    }

    [Fact]
    public async Task Sin_cambiar_la_contrasena_el_mismo_paso_intermedio_entra()
    {
        var (email, _, key) = await UserWithTwoFactorAsync("sello-igual");
        var client = NewClient(factory);
        await client.PostAsJsonAsync("/api/v1/auth/login", new { email, password = Password });

        var res = await client.PostAsJsonAsync("/api/v1/auth/login/2fa", new { code = TotpCodes.At(key, 1) });
        Assert.Equal(HttpStatusCode.OK, res.StatusCode);
        Assert.Equal(email, (await client.GetFromJsonAsync<JsonElement>("/api/v1/auth/me")).GetProperty("email").GetString());
    }

    [Fact]
    public async Task Una_cookie_intermedia_sin_sello_no_sirve()
    {
        // La forma que tenía la cookie con .NET 10: solo el id.
        var (_, id, key) = await UserWithTwoFactorAsync("sello-sin");
        var res = await PostCodeWithCookieAsync(Forge([new Claim(ClaimTypes.Name, id.ToString())]), TotpCodes.At(key, 1));
        Assert.Equal(HttpStatusCode.Unauthorized, res.StatusCode);
        Assert.Equal("Auth.TwoFactorExpired", await TitleAsync(res));
    }

    [Fact]
    public async Task Una_cookie_intermedia_con_otro_sello_no_sirve()
    {
        var (_, id, key) = await UserWithTwoFactorAsync("sello-otro");
        var res = await PostCodeWithCookieAsync(
            Forge([new Claim(ClaimTypes.Name, id.ToString()), new Claim(StampClaimType, "NO-ES-EL-SELLO")]),
            TotpCodes.At(key, 1));
        Assert.Equal(HttpStatusCode.Unauthorized, res.StatusCode);
        Assert.Equal("Auth.TwoFactorExpired", await TitleAsync(res));
    }

    [Fact]
    public async Task Una_cookie_intermedia_con_el_sello_vigente_entra()
    {
        // Control de los dos de arriba: la cookie armada a mano es fiel, lo
        // único que los hace fallar es el sello.
        var (_, id, key) = await UserWithTwoFactorAsync("sello-vigente");
        var stamp = await StampAsync(factory.Services, id);
        var res = await PostCodeWithCookieAsync(
            Forge([new Claim(ClaimTypes.Name, id.ToString()), new Claim(StampClaimType, stamp)]),
            TotpCodes.At(key, 1));
        Assert.Equal(HttpStatusCode.OK, res.StatusCode);
    }

    [Fact]
    public async Task Una_cookie_intermedia_ilegible_no_sirve()
    {
        var (_, _, key) = await UserWithTwoFactorAsync("sello-basura");
        var res = await PostCodeWithCookieAsync($"{CookieOptions.Cookie.Name}=CfDJ8basura", TotpCodes.At(key, 1));
        Assert.Equal(HttpStatusCode.Unauthorized, res.StatusCode);
        Assert.Equal("Auth.TwoFactorExpired", await TitleAsync(res));
    }

    [Fact]
    public async Task El_paso_de_configurarla_no_mira_el_sello_pero_la_contrasena_vieja_no_la_activa()
    {
        // Así es hoy: el paso intermedio "para configurarla" sigue sirviendo
        // después de un cambio de contraseña (no compara el sello), pero
        // activarla pide la contraseña, y la vieja ya no alcanza.
        await using var app = factory.WithWebHostBuilder(b => b.UseSetting("Auth:RequireTwoFactorForAdmins", "true"));
        var store = await Merchant.CreateAsync(factory, "sello-config");
        var (email, id) = await CreateUserAsync(app.Services, "sello-config");
        using (var scope = app.Services.CreateScope())
            await scope.ServiceProvider.GetRequiredService<IMembershipService>().AddAsync(id, store.TenantId, Roles.Owner);

        var client = NewClient(app);
        var login = await client.PostAsJsonAsync("/api/v1/auth/login", new { email, password = Password });
        Assert.True((await login.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("twoFactorSetupRequired").GetBoolean());

        await ChangePasswordAsync(app.Services, id);

        Assert.Equal(HttpStatusCode.OK, (await client.GetAsync("/api/v1/auth/2fa")).StatusCode);
        var setup = await client.PostAsJsonAsync("/api/v1/auth/2fa/setup", new { });
        Assert.Equal(HttpStatusCode.OK, setup.StatusCode);
        var key = (await setup.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("sharedKey").GetString()!;

        var old = await client.PostAsJsonAsync("/api/v1/auth/2fa/enable", new { code = TotpCodes.At(key, 0), password = Password });
        Assert.Equal(HttpStatusCode.BadRequest, old.StatusCode);
        Assert.Equal("Auth.InvalidPassword", await TitleAsync(old));
        Assert.Equal(HttpStatusCode.Unauthorized, (await client.GetAsync("/api/v1/auth/me")).StatusCode);
    }

    // ---------------------------------------------------------------- ayudas

    private static HttpClient NewClient(WebApplicationFactory<Program> app) =>
        app.CreateDefaultClient(new CookieContainerHandler());

    private string StampClaimType =>
        factory.Services.GetRequiredService<IOptions<IdentityOptions>>().Value.ClaimsIdentity.SecurityStampClaimType;

    private CookieAuthenticationOptions CookieOptions =>
        factory.Services.GetRequiredService<IOptionsMonitor<CookieAuthenticationOptions>>().Get(IdentityConstants.TwoFactorUserIdScheme);

    private static async Task<(string Email, Guid Id)> CreateUserAsync(IServiceProvider services, string tag)
    {
        var email = $"{tag}-{Guid.NewGuid():N}@test.local";
        using var scope = services.CreateScope();
        var users = scope.ServiceProvider.GetRequiredService<UserManager<AppUser>>();
        var user = new AppUser { UserName = email, Email = email, DisplayName = "Test", EmailConfirmed = true };
        var created = await users.CreateAsync(user, Password);
        Assert.True(created.Succeeded, string.Join(", ", created.Errors.Select(e => e.Description)));
        return (email, user.Id);
    }

    /// <summary>Una persona con la verificación activa (y sin sesión abierta); devuelve la clave de la app.</summary>
    private async Task<(string Email, Guid Id, string Key)> UserWithTwoFactorAsync(string tag)
    {
        var (email, id) = await CreateUserAsync(factory.Services, tag);
        var client = NewClient(factory);
        Assert.Equal(HttpStatusCode.OK, (await client.PostAsJsonAsync("/api/v1/auth/login", new { email, password = Password })).StatusCode);
        var setup = await client.PostAsJsonAsync("/api/v1/auth/2fa/setup", new { });
        Assert.Equal(HttpStatusCode.OK, setup.StatusCode);
        var key = (await setup.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("sharedKey").GetString()!;
        Assert.Equal(HttpStatusCode.OK, (await client.PostAsJsonAsync("/api/v1/auth/2fa/enable", new { code = TotpCodes.At(key, 0), password = Password })).StatusCode);
        return (email, id, key);
    }

    private static async Task ChangePasswordAsync(IServiceProvider services, Guid id)
    {
        using var scope = services.CreateScope();
        var users = scope.ServiceProvider.GetRequiredService<UserManager<AppUser>>();
        var user = await users.FindByIdAsync(id.ToString());
        Assert.True((await users.ChangePasswordAsync(user!, Password, NewPassword)).Succeeded);
    }

    private static async Task<string> StampAsync(IServiceProvider services, Guid id)
    {
        using var scope = services.CreateScope();
        var users = scope.ServiceProvider.GetRequiredService<UserManager<AppUser>>();
        return (await users.GetSecurityStampAsync((await users.FindByIdAsync(id.ToString()))!))!;
    }

    /// <summary>La cookie intermedia con estos claims, firmada como la firma la API.</summary>
    private string Forge(IEnumerable<Claim> claims)
    {
        var options = CookieOptions;
        var principal = new ClaimsPrincipal(new ClaimsIdentity(claims, IdentityConstants.TwoFactorUserIdScheme));
        var props = new AuthenticationProperties { IssuedUtc = DateTimeOffset.UtcNow, ExpiresUtc = DateTimeOffset.UtcNow.AddMinutes(5) };
        var ticket = new AuthenticationTicket(principal, props, IdentityConstants.TwoFactorUserIdScheme);
        return $"{options.Cookie.Name}={options.TicketDataFormat.Protect(ticket)}";
    }

    private async Task<HttpResponseMessage> PostCodeWithCookieAsync(string cookie, string code)
    {
        var client = factory.CreateDefaultClient();
        using var req = new HttpRequestMessage(HttpMethod.Post, "/api/v1/auth/login/2fa") { Content = JsonContent.Create(new { code }) };
        req.Headers.Add("Cookie", cookie);
        return await client.SendAsync(req);
    }

    private static async Task<string?> TitleAsync(HttpResponseMessage res) =>
        (await res.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("title").GetString();
}
