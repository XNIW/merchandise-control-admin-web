import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { runInNewContext } from "node:vm";
import { createElement as element } from "react";
import * as react from "react";
import * as jsx from "react/jsx-runtime";
import { renderToStaticMarkup } from "react-dom/server";
import ts from "typescript";

const fileName = "src/components/shop/ShopShell.tsx";
const { outputText } = ts.transpileModule(readFileSync(fileName, "utf8"), {
  fileName,
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, jsx: ts.JsxEmit.ReactJSX },
});
const first = { shopId: "a", role: "shop_owner", shopCode: "AAA", shopName: "Negozio A", shopStatus: "active", companyRut: "1111" };
const second = { ...first, shopId: "b", role: "shop_manager", shopCode: "BBB", shopName: "Negozio B", companyRut: "2222" };

function render(query, shops = [first], staff = false, navigation) {
  let cursor = 0;
  const modules = {
    react: navigation ? {
      ...react,
      useState(initial) {
        const index = cursor++;
        const { state } = navigation;
        if (!(index in state)) state[index] = typeof initial === "function" ? initial() : initial;
        return [state[index], (value) => { state[index] = typeof value === "function" ? value(state[index]) : value; }];
      },
    } : react,
    "react/jsx-runtime": jsx,
    "next/link": { default: ({ href, children, onClick }) => {
      if (navigation && href.startsWith("/shop/storefront")) navigation.click = onClick;
      return element("a", { href }, children);
    } },
    "next/navigation": {
      usePathname: () => navigation?.path ?? "/shop/storefront",
      useRouter: () => ({}),
      useSearchParams: () => new URLSearchParams(query),
    },
    "@/components/language-switcher": { LanguageSwitcher: () => null },
    "./shopLayout": { SHOP_ADMIN_CONTENT_FRAME_CLASS: "" },
  };
  const exports = {};
  runInNewContext(outputText, { exports, URL, window: { location: { origin: "http://localhost" } }, URLSearchParams, require: (id) => {
    assert.ok(Object.hasOwn(modules, id), id);
    return modules[id];
  } });
  const props = {
    principalKind: staff ? "pos_staff_manager" : "personal_account",
    signInMethodLabel: staff ? "STAFF" : "PERSONAL",
    principalRoleLabel: staff ? "Operatore" : "Titolare",
    selectedShopId: first.shopId, availableShops: shops, courierOnly: false,
    navigationSections: [{ key: "catalog", items: [{ key: "storefront", label: "Storefront", href: "/shop/storefront" }] }],
    sectionTitles: {}, sectionDescriptions: {}, sectionEyebrows: {}, sharedGuardrails: [],
    labels: { noShopSelected: "Scegli un negozio", switchShop: "Cambia negozio", adminConsole: "Admin",
      serverVerified: "Verificato", roles: { shop_owner: "Titolare", shop_manager: "Manager" } },
  };
  return renderToStaticMarkup(element(exports.ShopShell, props, "Esito del server"));
}

for (const shops of [[first], [first, second]]) {
  test(`Storefront con richiesta fuori ambito e ${shops.length} opzioni di accesso`, () => {
    const html = render("shop_id=denied&area=promotions", shops);
    assert.doesNotMatch(html, /href="[^"]*shop_id=|>Titolare<|>Verificato<|1\.111|>Negozio A</);
    assert.match(html, /<option[^>]*selected[^>]*>Scegli un negozio</);
    assert.match(html, /<option value="a">Negozio A/);
    assert.doesNotMatch(html, /value="denied"/);
    assert.match(html, /PERSONAL/);
    assert.match(html, /Esito del server/);
  });
}

test("Storefront: sessione staff senza cambio negozio dopo diniego", () => {
  const html = render("shop_id=denied", [first], true);
  assert.doesNotMatch(html, /shop_id=|>Operatore<|>Verificato<|<select|>Negozio A</);
  assert.match(html, /STAFF/);
  assert.match(html, /href="\/shop"/);
  assert.match(html, /Esito del server/);
});

test("Storefront: ruolo del negozio esplicitamente selezionato", () => {
  const html = render("shop_id=b", [first, second]);
  assert.match(html, /href="\/shop\/storefront\?shop_id=b"/);
  assert.match(html, />Manager</);
  assert.doesNotMatch(html, />Titolare</);
  assert.match(html, />Verificato</);
});

test("Storefront: senza shop_id usa il negozio autorizzato predefinito", () => {
  const html = render("area=promotions");
  assert.match(html, /href="\/shop\/storefront\?shop_id=a"/);
  assert.match(html, />Titolare</);
  assert.doesNotMatch(html, /<select/);
});

test("Storefront: lo staff autorizzato conserva ruolo dedicato e ambito unico", () => {
  const html = render("shop_id=a", [first], true);
  assert.match(html, />Operatore</);
  assert.match(html, /href="\/shop\/storefront\?shop_id=a"/);
  assert.doesNotMatch(html, /<select/);
});

const pageFile = "src/app/shop/storefront/page.tsx";
const pageCode = ts.transpileModule(readFileSync(pageFile, "utf8"), {
  fileName: pageFile,
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, jsx: ts.JsxEmit.ReactJSX },
}).outputText;

async function storefrontPage(status) {
  const request = { shop_id: "s", area: "images", result: "success" };
  const exports = {};
  const modules = {
    "react/jsx-runtime": jsx,
    "next/link": { default: ({ href, children }) => element("a", { href }, children) },
    "next/image": {}, "node:crypto": {}, "./actions": {}, "@/i18n/metadata": {},
    "@/app/shop/_components/ActionResultBanner": { ActionResultBanner: () => "BANNER" },
    "@/components/shop/shopLayout": { SHOP_ADMIN_CONTENT_FRAME_CLASS: "frame" },
    "./StorefrontImagesControl": { StorefrontImagesControl: () => "CONTROLS" },
    "@/server/shop-admin/storefront-read-model": {
      getStorefrontPublicationsReadModel: async ({requestedShopId}) => {
        assert.equal(requestedShopId, request.shop_id);
        return { status, reason: "Riscontro " + status, rows: [], selectedShopId: status === "ready" ? "s" : null,
          pagination: { total: 0 }, permissions: { canManageImages: false } };
      },
    },
  };
  runInNewContext(pageCode, { exports, URLSearchParams, require: (id) => {
    assert.ok(Object.hasOwn(modules, id), id);
    return modules[id];
  } });
  return renderToStaticMarkup(await exports.default({ searchParams: Promise.resolve(request) }));
}

for (const state of ["unauthorized", "not_configured", "error"]) {
  test("Storefront non mostra dati o conferme fittizie in stato " + state, async () => {
    const html = await storefrontPage(state);
    assert.match(html, /Storefront non disponibile/);
    assert.ok(html.includes("Riscontro " + state));
    assert.doesNotMatch(html, /Scope negozio autorizzato|Riepilogo Storefront|Sezioni Storefront|BANNER|CONTROLS|<form|href=/);
  });
}

test("Storefront realmente vuoto e autorizzato conserva il riepilogo e la navigazione", async () => {
  const html = await storefrontPage("ready");
  for (const item of ["Riepilogo Storefront", "Sezioni Storefront", "BANNER", "CONTROLS"]) {
    assert.ok(html.includes(item));
  }
  assert.doesNotMatch(html, /Storefront non disponibile/);
});

test("Storefront non riapre una transizione conclusa dopo cambio negozio o Indietro", () => {
  const nav = { state: [], path: "/shop/products" };
  const page = (id) => render("shop_id=" + id, [first, second], false, nav);
  page("a");
  nav.click({ button: 0 });
  assert.match(page("a"), /data-shop-navigation-pending="true"/);
  nav.path = "/shop/storefront";
  assert.match(page("a"), /Esito del server/);
  assert.match(page("b"), /Esito del server/);
  assert.match(page("denied"), /Esito del server/);
  nav.path = "/shop/products";
  assert.match(page("a"), /Esito del server/);
});
