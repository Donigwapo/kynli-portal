/**
 * server/auth.ts
 * Supabase email+password auth routes.
 * Replaces Manus OAuth entirely.
 *
 * POST /api/auth/login   — email + password → session cookie
 * POST /api/auth/logout  — clear session cookie
 * GET  /api/auth/me      — return current portal_user from cookie
 */

import type { Express, Request, Response } from "express";
import { SignJWT, jwtVerify } from "jose";
import {
  supabase,
  getPortalUserByUid,
  getPortalUserByEmail,
  markInviteAccepted,
  getStaffAssignments,
  getInviteByToken,
  getInvitationRoutingMetadataByToken,
  acceptInviteForPortalUserAtomic,
  acceptPortalInviteServiceAtomicV2,
  isServiceAwareInvitationOrchestrationEnabled,
  type PortalUser,
  type PortalTenant,
  type InvitationRoutingMetadata,
} from "./supabase";
import { getSessionCookieOptions } from "./_core/cookies";
import { COOKIE_NAME } from "@shared/const";

const JWT_SECRET = new TextEncoder().encode(process.env.JWT_SECRET || "fallback-secret-change-me");
const ONE_YEAR_MS = 365 * 24 * 60 * 60 * 1000;
export const VIEW_AS_CLIENT_COOKIE = "portal_view_as_tenant";
export const CLIENT_WORKSPACE_COOKIE = "portal_client_workspace_tenant";
const INVITE_CONTEXT_COOKIE = "portal_invite_context";

function normalizeEmail(value: string | null | undefined): string {
  return String(value ?? "").trim().toLowerCase();
}

// ─── Session token helpers ────────────────────────────────────────────────────

export async function createPortalSessionToken(user: PortalUser): Promise<string> {
  return new SignJWT({
    uid: user.supabase_uid,
    email: user.email,
    role: user.role,
    tenant_slug: user.tenant_slug,
  })
    .setProtectedHeader({ alg: "HS256" })
    .setIssuedAt()
    .setExpirationTime("365d")
    .sign(JWT_SECRET);
}

export async function verifyPortalSessionToken(token: string): Promise<{
  uid: string;
  email: string;
  role: "client" | "admin";
  tenant_slug: string | null;
} | null> {
  try {
    const { payload } = await jwtVerify(token, JWT_SECRET);
    return payload as {
      uid: string;
      email: string;
      role: "client" | "admin";
      tenant_slug: string | null;
    };
  } catch {
    return null;
  }
}

// ─── Get current user from request ───────────────────────────────────────────

export async function getPortalUserFromRequest(req: Request): Promise<PortalUser | null> {
  const token = req.cookies?.[COOKIE_NAME];
  if (!token) return null;

  const payload = await verifyPortalSessionToken(token);
  if (!payload) return null;

  // Fetch fresh user data from DB
  const user = await getPortalUserByEmail(payload.email);
  if (!user) return null;

  const status = (user.status ?? "active");
  if (status !== "active") return null;

  return user;
}

// ─── Register auth routes ─────────────────────────────────────────────────────

export function registerAuthRoutes(app: Express) {
  function readInviteContext(req: Request): { inviteToken: string; tenantSlug: string } | null {
    const raw = String(req.cookies?.[INVITE_CONTEXT_COOKIE] || "").trim();
    if (!raw) return null;
    const [inviteToken, tenantSlug] = raw.split("|");
    if (!inviteToken || !tenantSlug) return null;
    return {
      inviteToken: inviteToken.trim(),
      tenantSlug: tenantSlug.trim(),
    };
  }

  function writeInviteContext(req: Request, res: Response, inviteToken: string, tenantSlug: string): void {
    const cookieOptions = getSessionCookieOptions(req);
    res.cookie(INVITE_CONTEXT_COOKIE, `${inviteToken}|${tenantSlug}`, {
      ...cookieOptions,
      maxAge: 1000 * 60 * 30,
      sameSite: "lax",
      path: "/",
    });
  }

  function clearInviteContext(req: Request, res: Response): void {
    const cookieOptions = getSessionCookieOptions(req);
    res.clearCookie(INVITE_CONTEXT_COOKIE, { ...cookieOptions, path: "/" });
  }

  type TrustedSupabaseAuthEvidence = {
    uid: string;
    email: string;
  };

  type InviteContextEligibility = {
    hasContext: boolean;
    context: { inviteToken: string; tenantSlug: string } | null;
    routing: InvitationRoutingMetadata | null;
    shouldAttemptClientAcceptance: boolean;
    blockedReason: string | null;
  };

  function isScopedClientInviteRouting(meta: InvitationRoutingMetadata): boolean {
    return meta.routingClass === "scoped_client_monthly" || meta.routingClass === "scoped_client_tax";
  }

  async function evaluateInviteContextEligibility(req: Request): Promise<InviteContextEligibility> {
    const context = readInviteContext(req);
    if (!context) {
      return {
        hasContext: false,
        context: null,
        routing: null,
        shouldAttemptClientAcceptance: false,
        blockedReason: null,
      };
    }

    let routing: InvitationRoutingMetadata | null = null;
    try {
      routing = await getInvitationRoutingMetadataByToken(context.inviteToken);
    } catch {
      return {
        hasContext: true,
        context,
        routing: null,
        shouldAttemptClientAcceptance: false,
        blockedReason: "invite_lookup_failed",
      };
    }

    if (!routing) {
      return {
        hasContext: true,
        context,
        routing: null,
        shouldAttemptClientAcceptance: false,
        blockedReason: "invite_not_found",
      };
    }

    if (routing.tenantSlug !== context.tenantSlug) {
      return {
        hasContext: true,
        context,
        routing,
        shouldAttemptClientAcceptance: false,
        blockedReason: "invite_context_tenant_mismatch",
      };
    }

    if (
      routing.routingClass === "unknown_invite_type" ||
      routing.routingClass === "client_inconsistent" ||
      routing.routingClass === "staff_scoped_invalid"
    ) {
      return {
        hasContext: true,
        context,
        routing,
        shouldAttemptClientAcceptance: false,
        blockedReason: "unsupported_invitation_scope",
      };
    }

    if (isScopedClientInviteRouting(routing) && !isServiceAwareInvitationOrchestrationEnabled()) {
      return {
        hasContext: true,
        context,
        routing,
        shouldAttemptClientAcceptance: false,
        blockedReason: "service_invites_not_activated",
      };
    }

    return {
      hasContext: true,
      context,
      routing,
      shouldAttemptClientAcceptance: routing.routingClass === "legacy_client_unscoped" || isScopedClientInviteRouting(routing),
      blockedReason: null,
    };
  }

  async function acceptInviteContextForClientSession(
    req: Request,
    res: Response,
    portalUser: PortalUser,
    contextOverride?: { inviteToken: string; tenantSlug: string } | null,
    trustedSupabaseAuthEvidence?: TrustedSupabaseAuthEvidence | null,
  ): Promise<{
    applied: boolean;
    tenantSlug?: string;
    reason?: string;
  }> {
    if (portalUser.role !== "client") {
      return { applied: false, reason: "non_client_role" };
    }

    const context = contextOverride ?? readInviteContext(req);
    if (!context) {
      return { applied: false, reason: "missing_context" };
    }

    let routing: InvitationRoutingMetadata | null = null;
    try {
      routing = await getInvitationRoutingMetadataByToken(context.inviteToken);
    } catch {
      clearInviteContext(req, res);
      return { applied: false, reason: "invite_lookup_failed" };
    }

    if (!routing) {
      clearInviteContext(req, res);
      return { applied: false, reason: "invite_not_found" };
    }

    if (routing.routingClass === "staff_unscoped") {
      clearInviteContext(req, res);
      return { applied: false, reason: "staff_invite_not_supported_in_client_acceptance" };
    }

    if (
      routing.routingClass === "unknown_invite_type" ||
      routing.routingClass === "client_inconsistent" ||
      routing.routingClass === "staff_scoped_invalid"
    ) {
      clearInviteContext(req, res);
      return { applied: false, reason: "unsupported_invitation_scope" };
    }

    if (isScopedClientInviteRouting(routing)) {
      // Fail closed before any scoped side effects while feature remains inactive.
      if (!isServiceAwareInvitationOrchestrationEnabled()) {
        clearInviteContext(req, res);
        return { applied: false, reason: "service_invites_not_activated" };
      }

      if (!trustedSupabaseAuthEvidence?.uid || !trustedSupabaseAuthEvidence?.email) {
        clearInviteContext(req, res);
        return { applied: false, reason: "scoped_requires_verified_supabase_auth" };
      }

      if (!routing.intendedPortalUserId || routing.intendedPortalUserId !== portalUser.id) {
        clearInviteContext(req, res);
        return { applied: false, reason: "intended_recipient_mismatch" };
      }

      const portalUserUid = String(portalUser.supabase_uid ?? "").trim();
      if (!portalUserUid || portalUserUid !== trustedSupabaseAuthEvidence.uid) {
        clearInviteContext(req, res);
        return { applied: false, reason: "supabase_uid_mismatch" };
      }

      const authEmail = normalizeEmail(trustedSupabaseAuthEvidence.email);
      const sessionEmail = normalizeEmail(portalUser.email);
      if (!authEmail || !sessionEmail || authEmail !== sessionEmail) {
        clearInviteContext(req, res);
        return { applied: false, reason: "authenticated_email_mismatch" };
      }

      const inviteEmail = normalizeEmail(routing.normalizedEmail);
      if (!inviteEmail || inviteEmail !== sessionEmail) {
        clearInviteContext(req, res);
        return { applied: false, reason: "invitation_email_mismatch" };
      }

      if (routing.tenantSlug !== context.tenantSlug) {
        clearInviteContext(req, res);
        return { applied: false, reason: "invite_context_tenant_mismatch" };
      }

      try {
        const acceptance = await acceptPortalInviteServiceAtomicV2({
          inviteToken: context.inviteToken,
          portalUserId: portalUser.id,
          supabaseUid: trustedSupabaseAuthEvidence.uid,
          userEmail: trustedSupabaseAuthEvidence.email,
        });

        if (!acceptance.applied || !acceptance.tenantSlug) {
          clearInviteContext(req, res);
          return { applied: false, reason: acceptance.reason ?? "scoped_invite_not_accepted" };
        }

        const cookieOptions = getSessionCookieOptions(req);
        res.cookie(CLIENT_WORKSPACE_COOKIE, acceptance.tenantSlug, { ...cookieOptions, maxAge: ONE_YEAR_MS });
        clearInviteContext(req, res);

        return { applied: true, tenantSlug: acceptance.tenantSlug };
      } catch {
        clearInviteContext(req, res);
        return { applied: false, reason: "scoped_invite_accept_failed" };
      }
    }

    // Legacy null-service client invite path remains unchanged.
    const invite = await getInviteByToken(context.inviteToken);
    if (!invite) {
      clearInviteContext(req, res);
      return { applied: false, reason: "invite_not_found" };
    }

    const inviteEmail = normalizeEmail(invite.email);
    const sessionEmail = normalizeEmail(portalUser.email);
    if (!inviteEmail || !sessionEmail || inviteEmail !== sessionEmail) {
      clearInviteContext(req, res);
      return { applied: false, reason: "email_mismatch" };
    }

    try {
      const acceptance = await acceptInviteForPortalUserAtomic({
        inviteToken: context.inviteToken,
        portalUserId: portalUser.id,
        userEmail: portalUser.email,
      });

      if (!acceptance.applied || !acceptance.tenantSlug) {
        clearInviteContext(req, res);
        return { applied: false, reason: acceptance.reason ?? "invite_not_accepted" };
      }

      await markInviteAccepted(portalUser.email).catch(() => undefined);

      const cookieOptions = getSessionCookieOptions(req);
      res.cookie(CLIENT_WORKSPACE_COOKIE, acceptance.tenantSlug, { ...cookieOptions, maxAge: ONE_YEAR_MS });

      clearInviteContext(req, res);

      return { applied: true, tenantSlug: acceptance.tenantSlug };
    } catch {
      clearInviteContext(req, res);
      return { applied: false, reason: "invite_accept_failed" };
    }
  }

  app.get("/invite/:inviteToken", async (req: Request, res: Response) => {
    const rawToken = String(req.params.inviteToken || "").trim();
    if (!rawToken) {
      res.status(404).send("Invite not found");
      return;
    }

    let routing: InvitationRoutingMetadata | null = null;
    try {
      routing = await getInvitationRoutingMetadataByToken(rawToken);
    } catch {
      res.status(404).send("Invite not found");
      return;
    }

    if (!routing) {
      res.status(404).send("Invite not found");
      return;
    }

    if (
      routing.routingClass === "unknown_invite_type" ||
      routing.routingClass === "client_inconsistent" ||
      routing.routingClass === "staff_scoped_invalid"
    ) {
      res.status(403).send("Invitation scope is invalid.");
      return;
    }

    const now = Date.now();
    const expiresAtMs = routing.expiresAt ? new Date(routing.expiresAt).getTime() : NaN;

    if (routing.revokedAt) {
      res.status(410).send("Invite no longer valid");
      return;
    }

    if (routing.status !== "pending") {
      if (routing.status === "expired") {
        res.status(410).send("Invite expired");
      } else if (routing.status === "revoked") {
        res.status(410).send("Invite no longer valid");
      } else {
        res.status(404).send("Invite not found");
      }
      return;
    }

    if (!Number.isFinite(expiresAtMs)) {
      res.status(403).send("Invitation scope is invalid.");
      return;
    }

    if (expiresAtMs <= now) {
      res.status(410).send("Invite expired");
      return;
    }

    if (isScopedClientInviteRouting(routing) && !isServiceAwareInvitationOrchestrationEnabled()) {
      res.status(403).send("Service-specific invitations are not active yet.");
      return;
    }

    const invite = await getInviteByToken(rawToken);
    if (!invite || !invite.supabase_link) {
      res.status(404).send("Invite not found");
      return;
    }

    if (routing.routingClass === "staff_unscoped") {
      // Staff invitation redirect only after status/revocation/expiry/link validations.
      res.redirect(302, invite.supabase_link);
      return;
    }

    writeInviteContext(req, res, rawToken, routing.tenantSlug);

    const existingUser = await getPortalUserFromRequest(req);
    if (existingUser) {
      const accepted = await acceptInviteContextForClientSession(
        req,
        res,
        existingUser,
        { inviteToken: rawToken, tenantSlug: routing.tenantSlug },
      );

      if (accepted.applied) {
        res.redirect(302, "/portal/profile");
        return;
      }

      res.status(403).send("Invitation could not be accepted for this account.");
      return;
    }

    res.redirect(302, invite.supabase_link);
  });

  async function resolvePortalUserFromAuthUser(authUser: {
    id: string;
    email?: string | null;
  }): Promise<PortalUser | null> {
    let portalUser = await getPortalUserByUid(authUser.id);
    if (portalUser) {
      console.info("[Auth] portal user found by supabase_uid", { uid: authUser.id, email: portalUser.email });
      return portalUser;
    }

    const email = (authUser.email ?? "").trim().toLowerCase();

    if (email) {
      console.info("[Auth] searching portal_users by email", { email });
      portalUser = await getPortalUserByEmail(email);

      if (portalUser) {
        console.info("[Auth] portal_users match found", {
          email,
          tenant_slug: portalUser.tenant_slug,
          hadSupabaseUid: Boolean(portalUser.supabase_uid),
        });

        if (!portalUser.supabase_uid) {
          await supabase
            .from("portal_users")
            .update({ supabase_uid: authUser.id, updated_at: new Date().toISOString() })
            .eq("email", email);

          portalUser = { ...portalUser, supabase_uid: authUser.id };
          console.info("[Auth] linked supabase_uid to existing portal_user", { email, uid: authUser.id });
        }

        return portalUser;
      }

      console.info("[Auth] no portal_users match; searching portal_tenants by email", { email });
      const { data: tenantByEmail } = await supabase
        .from("portal_tenants")
        .select("slug, company_name, contact_name, email")
        .ilike("email", email)
        .maybeSingle();

      let matchedTenant: Pick<PortalTenant, "slug" | "company_name" | "contact_name" | "email"> | null =
        (tenantByEmail as Pick<PortalTenant, "slug" | "company_name" | "contact_name" | "email"> | null) ?? null;

      if (!matchedTenant) {
        console.info("[Auth] no portal_tenants.email match; searching portal_tenants by contact_name", { email });
        const { data: tenantByContactEmail, error: contactLookupError } = await supabase
          .from("portal_tenants")
          .select("slug, company_name, contact_name, email")
          .ilike("contact_name", email)
          .maybeSingle();

        if (contactLookupError) {
          console.warn("[Auth] portal_tenants contact_name lookup failed", { email, error: contactLookupError.message });
        }

        matchedTenant =
          (tenantByContactEmail as Pick<PortalTenant, "slug" | "company_name" | "contact_name" | "email"> | null) ??
          null;
      }

      if (matchedTenant) {
        console.info("[Auth] matched tenant record for callback-session", {
          searchedTable: "portal_tenants",
          email,
          slug: matchedTenant.slug,
        });

        const { data: createdPortalUser, error: createError } = await supabase
          .from("portal_users")
          .upsert(
            {
              supabase_uid: authUser.id,
              email,
              name: matchedTenant.contact_name ?? matchedTenant.company_name,
              role: "client",
              tenant_slug: matchedTenant.slug,
              must_reset_password: false,
              invite_accepted: true,
              updated_at: new Date().toISOString(),
            },
            { onConflict: "email" },
          )
          .select("*")
          .single();

        if (createError) {
          console.error("[Auth] failed to create/link portal_user from tenant match", {
            email,
            slug: matchedTenant.slug,
            error: createError.message,
          });
          return null;
        }

        console.info("[Auth] created/linked portal_user from tenant match", {
          email,
          slug: matchedTenant.slug,
          uid: authUser.id,
        });

        return createdPortalUser as PortalUser;
      }

      console.warn("[Auth] no portal account match found across searched tables", {
        email,
        searchedTables: ["portal_users", "portal_tenants.email", "portal_tenants.contact_name"],
      });
    }

    return null;
  }

  async function issueSessionCookie(req: Request, res: Response, portalUser: PortalUser) {
    const sessionToken = await createPortalSessionToken(portalUser);
    const cookieOptions = getSessionCookieOptions(req);
    res.cookie(COOKIE_NAME, sessionToken, { ...cookieOptions, maxAge: ONE_YEAR_MS });
  }

  // POST /api/auth/login
  app.post("/api/auth/login", async (req: Request, res: Response) => {
    const { email, password } = req.body as { email?: string; password?: string };

    if (!email || !password) {
      res.status(400).json({ error: "Email and password are required" });
      return;
    }

    try {
      // Authenticate with Supabase Auth
      const { data: authData, error: authError } = await supabase.auth.signInWithPassword({
        email,
        password,
      });

      if (authError || !authData.user) {
        res.status(401).json({ error: "Invalid email or password" });
        return;
      }

      const inviteContextEligibility = await evaluateInviteContextEligibility(req);
      if (inviteContextEligibility.hasContext && inviteContextEligibility.blockedReason) {
        res.status(403).json({ error: "Invitation could not be accepted for this account." });
        return;
      }

      const portalUser = await resolvePortalUserFromAuthUser(authData.user);

      if (!portalUser) {
        res.status(403).json({ error: "No portal account found for this email. Contact your KynLi advisor." });
        return;
      }

      if ((portalUser.status ?? "active") !== "active") {
        res.status(403).json({ error: "Your account is inactive. Contact your administrator." });
        return;
      }

      await issueSessionCookie(req, res, portalUser);

      const hadInviteContext = Boolean(readInviteContext(req));

      const inviteAcceptance = await acceptInviteContextForClientSession(
        req,
        res,
        portalUser,
        undefined,
        { uid: authData.user.id, email: authData.user.email ?? portalUser.email },
      );

      if (hadInviteContext && !inviteAcceptance.applied) {
        res.status(403).json({ error: "Invitation could not be accepted for this account." });
        return;
      }

      res.json({
        success: true,
        user: {
          id: portalUser.id,
          email: portalUser.email,
          name: portalUser.name,
          role: portalUser.role,
          tenant_slug: portalUser.tenant_slug,
          must_reset_password: portalUser.must_reset_password,
        },
      });
    } catch (err) {
      console.error("[Auth] Login error:", err);
      res.status(500).json({ error: "Login failed. Please try again." });
    }
  });

  // POST /api/auth/logout
  app.post("/api/auth/logout", (req: Request, res: Response) => {
    const cookieOptions = getSessionCookieOptions(req);
    res.clearCookie(COOKIE_NAME, cookieOptions);
    res.clearCookie(VIEW_AS_CLIENT_COOKIE, cookieOptions);
    res.clearCookie(CLIENT_WORKSPACE_COOKIE, cookieOptions);
    res.clearCookie(INVITE_CONTEXT_COOKIE, { ...cookieOptions, path: "/" });
    res.json({ success: true });
  });

  // GET /api/auth/callback-session
  // Used by Supabase invite/magic-link callback on frontend to mint app JWT cookie.
  app.post("/api/auth/callback-session", async (req: Request, res: Response) => {
    const authHeader = req.headers.authorization;
    const token = authHeader?.startsWith("Bearer ") ? authHeader.slice(7) : "";
    if (!token) {
      res.status(400).json({ error: "Missing Supabase access token" });
      return;
    }

    try {
      const {
        data: { user: authUser },
        error,
      } = await supabase.auth.getUser(token);

      if (error || !authUser) {
        res.status(401).json({ error: "Invalid Supabase session token" });
        return;
      }

      const inviteContextEligibility = await evaluateInviteContextEligibility(req);
      if (inviteContextEligibility.hasContext && inviteContextEligibility.blockedReason) {
        res.status(403).json({ error: "Invitation could not be accepted for this account." });
        return;
      }

      const portalUser = await resolvePortalUserFromAuthUser(authUser);

      if (!portalUser) {
        res.status(403).json({ error: "No portal account found for this email." });
        return;
      }

      if ((portalUser.status ?? "active") !== "active") {
        res.status(403).json({ error: "Your account is inactive. Contact your administrator." });
        return;
      }

      await issueSessionCookie(req, res, portalUser);

      const hadInviteContext = Boolean(readInviteContext(req));

      const inviteAcceptance = await acceptInviteContextForClientSession(
        req,
        res,
        portalUser,
        undefined,
        { uid: authUser.id, email: authUser.email ?? portalUser.email },
      );

      if (hadInviteContext && !inviteAcceptance.applied) {
        res.status(403).json({ error: "Invitation could not be accepted for this account." });
        return;
      }

      res.json({
        success: true,
        user: {
          id: portalUser.id,
          email: portalUser.email,
          name: portalUser.name,
          role: portalUser.role,
          tenant_slug: portalUser.tenant_slug,
          must_reset_password: portalUser.must_reset_password,
        },
      });
    } catch (err) {
      console.error("[Auth] Callback session error:", err);
      res.status(500).json({ error: "Failed to establish session" });
    }
  });

  // GET /api/auth/me
  app.get("/api/auth/me", async (req: Request, res: Response) => {
    const user = await getPortalUserFromRequest(req);
    if (!user) {
      res.status(401).json({ error: "Not authenticated" });
      return;
    }
    res.json({
      id: user.id,
      email: user.email,
      name: user.name,
      role: user.role,
      tenant_slug: user.tenant_slug,
      must_reset_password: user.must_reset_password,
    });
  });

  // POST /api/auth/view-as-client/start
  app.post("/api/auth/view-as-client/start", async (req: Request, res: Response) => {
    const user = await getPortalUserFromRequest(req);
    if (!user) {
      res.status(401).json({ error: "Not authenticated" });
      return;
    }

    if (!(user.role === "admin" || user.role === "accounting_manager" || user.role === "tax_manager" || user.role === "accountant")) {
      res.status(403).json({ error: "View as Client is restricted to staff." });
      return;
    }

    const tenantSlugRaw = (req.body?.tenantSlug as string | undefined) ?? "";
    const tenantSlug = typeof tenantSlugRaw === "string" ? tenantSlugRaw.trim() : "";
    if (!tenantSlug) {
      res.status(400).json({ error: "tenantSlug is required" });
      return;
    }

    // Canonical tenant lookup by exact slug from DB (no lossy normalization).
    const { data: tenant, error: tenantError } = await supabase
      .from("portal_tenants")
      .select("slug, company_name, is_active")
      .eq("slug", tenantSlug)
      .maybeSingle();

    if (tenantError) {
      res.status(500).json({ error: tenantError.message });
      return;
    }

    if (!tenant) {
      res.status(404).json({ error: "Tenant not found" });
      return;
    }

    if (!tenant.is_active) {
      res.status(404).json({ error: "Tenant not found" });
      return;
    }

    if (user.role !== "admin") {
      const assignments = await getStaffAssignments(user.id);
      const assigned = assignments.some((a) => a.tenant_slug === tenant.slug);
      if (!assigned) {
        res.status(403).json({ error: "Tenant is not assigned to this staff member." });
        return;
      }
    }

    const cookieOptions = getSessionCookieOptions(req);
    res.cookie(VIEW_AS_CLIENT_COOKIE, tenant.slug, { ...cookieOptions, maxAge: ONE_YEAR_MS });
    res.json({
      success: true,
      tenantSlug: tenant.slug,
      workspace: {
        slug: tenant.slug,
        companyName: tenant.company_name,
      },
    });
  });

  // POST /api/auth/view-as-client/stop
  app.post("/api/auth/view-as-client/stop", async (req: Request, res: Response) => {
    const user = await getPortalUserFromRequest(req);
    if (!user) {
      res.status(401).json({ error: "Not authenticated" });
      return;
    }

    const cookieOptions = getSessionCookieOptions(req);
    res.clearCookie(VIEW_AS_CLIENT_COOKIE, cookieOptions);
    res.clearCookie(CLIENT_WORKSPACE_COOKIE, cookieOptions);
    res.json({ success: true });
  });

  // GET /api/auth/view-as-client/current
  app.get("/api/auth/view-as-client/current", async (req: Request, res: Response) => {
    const user = await getPortalUserFromRequest(req);
    if (!user) {
      res.status(401).json({ error: "Not authenticated" });
      return;
    }

    const rawCookieSlug = (req.cookies?.[VIEW_AS_CLIENT_COOKIE] as string | undefined) ?? "";
    const tenantSlug = typeof rawCookieSlug === "string" ? rawCookieSlug.trim() : "";

    if (!tenantSlug) {
      res.json({ tenantSlug: null, workspace: null });
      return;
    }

    const { data: tenant, error } = await supabase
      .from("portal_tenants")
      .select("slug, company_name, is_active")
      .eq("slug", tenantSlug)
      .maybeSingle();

    if (error || !tenant || !tenant.is_active) {
      const cookieOptions = getSessionCookieOptions(req);
      res.clearCookie(VIEW_AS_CLIENT_COOKIE, cookieOptions);
      res.clearCookie(CLIENT_WORKSPACE_COOKIE, cookieOptions);
      res.json({ tenantSlug: null, workspace: null });
      return;
    }

    if (user.role !== "admin") {
      if (!(user.role === "accounting_manager" || user.role === "tax_manager" || user.role === "accountant")) {
        const cookieOptions = getSessionCookieOptions(req);
        res.clearCookie(VIEW_AS_CLIENT_COOKIE, cookieOptions);
        res.clearCookie(CLIENT_WORKSPACE_COOKIE, cookieOptions);
        res.status(403).json({ error: "View as Client is restricted to staff.", tenantSlug: null, workspace: null });
        return;
      }

      const assignments = await getStaffAssignments(user.id);
      const assigned = assignments.some((a) => a.tenant_slug === tenant.slug);
      if (!assigned) {
        const cookieOptions = getSessionCookieOptions(req);
        res.clearCookie(VIEW_AS_CLIENT_COOKIE, cookieOptions);
        res.clearCookie(CLIENT_WORKSPACE_COOKIE, cookieOptions);
        res.status(403).json({ error: "Tenant is not assigned to this staff member.", tenantSlug: null, workspace: null });
        return;
      }
    }

    res.json({
      tenantSlug: tenant.slug,
      workspace: {
        slug: tenant.slug,
        companyName: tenant.company_name,
      },
    });
  });

  // POST /api/auth/change-password
  app.post("/api/auth/change-password", async (req: Request, res: Response) => {
    const user = await getPortalUserFromRequest(req);
    if (!user) {
      res.status(401).json({ error: "Not authenticated" });
      return;
    }

    const { newPassword } = req.body as { newPassword?: string };
    if (!newPassword || newPassword.length < 8) {
      res.status(400).json({ error: "Password must be at least 8 characters" });
      return;
    }

    try {
      if (!user.supabase_uid) {
        res.status(400).json({ error: "Account not linked to auth provider" });
        return;
      }

      const { error } = await supabase.auth.admin.updateUserById(user.supabase_uid, {
        password: newPassword,
      });

      if (error) {
        res.status(400).json({ error: error.message });
        return;
      }

      // Clear must_reset_password flag
      await supabase
        .from("portal_users")
        .update({ must_reset_password: false, updated_at: new Date().toISOString() })
        .eq("id", user.id);

      res.json({ success: true });
    } catch (err) {
      console.error("[Auth] Change password error:", err);
      res.status(500).json({ error: "Password change failed" });
    }
  });
}
