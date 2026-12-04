/**
 * server/supabase.ts
 * Supabase admin client + all data query helpers.
 * Replaces MySQL/Drizzle for all portal data operations.
 */

import { createClient } from "@supabase/supabase-js";
import { randomBytes } from "crypto";

const SUPABASE_URL = process.env.SUPABASE_URL!;
const SUPABASE_SERVICE_KEY = process.env.SUPABASE_SERVICE_ROLE_KEY!;
const SUPABASE_URL_SAFE = (() => {
  try {
    const u = new URL(SUPABASE_URL);
    return `${u.protocol}//${u.host}`;
  } catch {
    return "invalid_supabase_url";
  }
})();

if (!SUPABASE_URL || !SUPABASE_SERVICE_KEY) {
  throw new Error("SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY must be set");
}

function decodeJwtPayload(token: string): Record<string, unknown> | null {
  try {
    const part = token.split(".")[1];
    if (!part) return null;
    const normalized = part.replace(/-/g, "+").replace(/_/g, "/");
    const padded = normalized + "=".repeat((4 - (normalized.length % 4)) % 4);
    const json = Buffer.from(padded, "base64").toString("utf8");
    return JSON.parse(json) as Record<string, unknown>;
  } catch {
    return null;
  }
}

function isLikelyServiceRoleKey(key: string): boolean {
  const payload = decodeJwtPayload(key);
  if (!payload) return false;
  return payload.role === "service_role" || payload.supabase_admin === true;
}

function isMissingColumnError(error: unknown, columnName: string): boolean {
  const msg = String((error as any)?.message ?? error ?? "").toLowerCase();
  return msg.includes("schema cache") && msg.includes(columnName.toLowerCase());
}

function errorWithStack(error: unknown): { message: string; stack: string | null } {
  if (error instanceof Error) {
    return { message: error.message, stack: error.stack ?? null };
  }
  return { message: String(error), stack: null };
}

// Service-role client — bypasses RLS, used for all server-side operations
export const supabase = createClient(SUPABASE_URL, SUPABASE_SERVICE_KEY, {
  auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
  global: {
    headers: {
      Authorization: `Bearer ${SUPABASE_SERVICE_KEY}`,
    },
  },
});

const PROD_PORTAL_ORIGIN = "https://portal.kynliconsulting.com";

function resolvePortalOrigin(portalOrigin?: string): string {
  const explicit = (portalOrigin && portalOrigin.trim()) || "";
  const envOrigin = (
    process.env.PORTAL_ORIGIN ||
    process.env.PUBLIC_PORTAL_ORIGIN ||
    process.env.APP_URL ||
    ""
  ).trim();

  // Prefer explicit/browser origin, then env origin, then hard production default.
  // This avoids accidental localhost fallback in misconfigured production NODE_ENV.
  return (explicit || envOrigin || PROD_PORTAL_ORIGIN).replace(/\/$/, "");
}

function getInviteRedirectTo(portalOrigin?: string): string {
  return `${resolvePortalOrigin(portalOrigin)}/auth/callback`;
}

function getBrandedInviteUrl(inviteToken: string, portalOrigin?: string): string {
  return `${resolvePortalOrigin(portalOrigin)}/invite/${inviteToken}`;
}

// ─── Types ────────────────────────────────────────────────────────────────────

export type StaffRole = "admin" | "accounting_manager" | "tax_manager" | "accountant";
export type UserRole = StaffRole | "client";

export type PortalUserStatus = "active" | "inactive";

export type PortalUser = {
  id: number;
  supabase_uid: string | null;
  email: string;
  name: string | null;
  role: UserRole;
  tenant_slug: string | null;
  must_reset_password: boolean;
  status?: PortalUserStatus | null;
  deactivated_at?: string | null;
  deactivated_by?: number | null;
  last_deactivation_event_id?: string | null;
  invite_sent_at?: string | null;
  invite_accepted?: boolean;
  created_at: string;
  updated_at: string;
};

export type TenantInviteStatus = "not_sent" | "pending" | "accepted" | "expired" | "revoked";
export type TenantAccessStatus = "not_sent" | "pending_setup" | "accepted" | "granted";
export type TenantAccessGrantSource = "legacy" | "admin_granted" | "invite_accepted";

export function isEligibleExistingClientForImmediateGrant(user: PortalUser | null | undefined): boolean {
  return Boolean(
    user &&
      user.role === "client" &&
      (user.status ?? "active") === "active" &&
      user.supabase_uid,
  );
}


async function isSupabaseAuthUserVerified(supabaseUid: string): Promise<boolean> {
  const uid = String(supabaseUid || "").trim();
  if (!uid) return false;

  const { data, error } = await supabase.auth.admin.getUserById(uid);
  if (error || !data?.user) return false;

  const user = data.user as any;
  const emailConfirmedAt = user.email_confirmed_at || user.confirmed_at || null;
  const isBanned = Boolean(user.banned_until);
  return Boolean(emailConfirmedAt) && !isBanned;
}

export function isValidPendingTenantInvite(invite: PortalInviteRow | null | undefined, nowMs = Date.now()): boolean {
  if (!invite) return false;
  const status = String(invite.status || "").trim().toLowerCase();
  if (status !== "pending") return false;
  if (invite.revoked_at) return false;
  const expiresMs = invite.expires_at ? new Date(invite.expires_at).getTime() : NaN;
  return !Number.isFinite(expiresMs) || expiresMs > nowMs;
}

export function resolveTenantMemberInviteStatus(input: {
  latestInvite: PortalInviteRow | null;
  hasWorkspaceAccess: boolean;
  source: TenantMember["source"];
  nowMs?: number;
}): TenantInviteStatus {
  const { latestInvite, hasWorkspaceAccess, source } = input;
  const nowMs = input.nowMs ?? Date.now();

  if (source === "staff_assignment" || source === "global_staff") return "not_sent";
  if (!latestInvite) return "not_sent";

  const status = String(latestInvite.status || "").trim().toLowerCase();
  const isRevoked = !!latestInvite.revoked_at || status === "revoked";
  const expiresMs = latestInvite.expires_at ? new Date(latestInvite.expires_at).getTime() : NaN;
  const isExpired = status === "expired" || (status === "pending" && Number.isFinite(expiresMs) && expiresMs <= nowMs);

  if (isRevoked) return "revoked";
  if (isExpired) return "expired";
  if (status === "accepted" || status === "used") return "accepted";
  if (status === "pending") return "pending";
  return "not_sent";
}

export type TenantMember = {
  id: number;
  email: string;
  name: string | null;
  role: UserRole;
  tenant_slug: string | null;
  invite_sent_at?: string | null;
  invite_accepted?: boolean;
  invite_status?: TenantInviteStatus;
  access_status?: TenantAccessStatus;
  access_grant_source?: TenantAccessGrantSource | null;
  has_workspace_access?: boolean;
  source: "tenant_user" | "workspace_owner" | "workspace_member" | "staff_assignment" | "global_staff";
};

export function resolveTenantMemberAccessStatus(input: {
  source: TenantMember["source"];
  hasWorkspaceAccess: boolean;
  accessGrantSource?: TenantAccessGrantSource | null;
  inviteStatus?: TenantInviteStatus;
}): TenantAccessStatus {
  const source = input.source;
  const hasWorkspaceAccess = Boolean(input.hasWorkspaceAccess);
  const grantSource = input.accessGrantSource ?? null;
  const inviteStatus = input.inviteStatus ?? "not_sent";

  if (source === "staff_assignment" || source === "global_staff") return "not_sent";

  if (hasWorkspaceAccess || source === "workspace_owner" || source === "workspace_member") {
    if (grantSource === "invite_accepted") return "accepted";
    return "granted";
  }

  if (inviteStatus === "pending") return "pending_setup";
  return "not_sent";
}

export type StaffAssignment = {
  id: number;
  staff_id: number;
  tenant_slug: string;
  assigned_at: string;
};

export type StaffDeactivationSnapshotRow = {
  id: number;
  deactivation_event_id: string;
  staff_user_id: number;
  tenant_slug: string;
  original_assigned_at: string | null;
  snapshot_at: string;
  restoration_status: "pending" | "restored" | "skipped_conflict" | "skipped_ineligible" | "skipped_missing_client" | "skipped_not_authorized";
  restoration_reason: string | null;
  restored_at: string | null;
};

export type StaffReactivationPreviewItem = {
  tenant_slug: string;
  tenant_name: string | null;
  classification: "eligible_restore" | "assigned_to_active_accountant" | "client_inactive_or_missing" | "not_authorized";
  blocking_staff_ids: number[];
  blocking_staff_names: string[];
};

export type PortalTenant = {
  id: number;
  slug: string;
  company_name: string;
  contact_name: string | null;
  email: string | null;
  package_tier: "legacy" | "momentum" | "growth_1" | "growth_2" | "cfo";
  is_active: boolean;
  is_churned: boolean;
  ghl_notes: string | null;
  invite_sent_at: string | null;
  invite_accepted: boolean;
  created_at: string;
  updated_at: string;
};

export type Financial = {
  id: number;
  year: number;
  month: number;
  revenue: number;
  budget_revenue: number;
  expenses: number;
  budget_expenses: number;
  net_profit: number;
  net_profit_margin: number;
  cogs_actual?: number;
  cogs_budget?: number | null;
  other_income_actual?: number;
  other_income_budget?: number | null;
  other_expense_actual?: number;
  other_expense_budget?: number | null;
  source_import_id?: string | null;
  source_document_id?: string | null;
  summary?: string | null;
};

export type LineItem = {
  id: number;
  year: number;
  month: number;
  type: "income" | "expense";
  label: string;
  amount: number;
  budget_amount?: number | null;
};

export type CoachingItem = {
  id: number;
  year: number;
  quarter: number;
  title: string;
  description: string | null;
  completed: boolean;
  sort_order: number;
};

export type KpiMetric = {
  id: number;
  year: number;
  month: number;
  cac: number;
  churn_rate: number;
  ltv: number;
};

export type TimeLog = {
  id: number;
  year: number;
  month: number;
  log_date: string | null;
  team_member: string | null;
  task_category: string | null;
  focus_area: string;
  hours: number;
  minutes: number | null;
  delegation_note: string | null;
  created_at?: string;
};

export type TeamMember = {
  id: number;
  slug: string;
  name: string;
  created_at?: string;
};

export type SalesTracker = {
  id: number;
  year: number;
  month: number;
  goal_clients: number;
  signed_clients: number;
  referral_count: number;
  outbound_count: number;
};

export type ChatMessage = {
  id: number;
  sender_user_id: number | null;
  sender_role: "client" | "admin";
  sender_name: string;
  // Legacy compatibility (older tenant chat tables)
  sender?: string | null;
  role?: string | null;
  message: string | null;       // null if file-only message
  read: boolean;
  // File attachment fields (null if text-only)
  file_key: string | null;
  file_url: string | null;
  file_name: string | null;
  file_size: number | null;
  mime_type: string | null;
  // Auto-archive classification
  archive_year: number | null;
  archive_month: number | null; // 1–12
  portal_document_id: number | null;
  // Lightweight reply metadata (global chat)
  reply_to_message_id?: number | null;
  reply_to_sender_name?: string | null;
  reply_to_message_preview?: string | null;
  // Thread support
  thread_id: number | null;    // null = top-level message; set = reply to thread_id
  reply_count: number;         // denormalized count of direct replies
  created_at: string;
};

export type ClientRosterEntry = {
  id: number;
  client_name: string;
  package: string;
  monthly_amount: number;
  signed_date: string | null;
  status: "active" | "churned";
  tenure_months: number;
  ltv: number;
  total_income: number;
  notes: string | null;
  created_at: string;
  updated_at: string;
};

export type ClientRosterServiceRow = {
  id: number;
  tenant_slug: string;
  roster_entry_id: number | null;
  client_name: string;
  service_name: string;
  monthly_amount: number;
  service_start_date: string | null;
  status: "active" | "inactive" | "churned";
  created_at: string;
  updated_at: string;
};

export type ClientRosterServiceInput = {
  name: string;
  monthlyAmount: number;
  startDate: string | null;
  status: "active" | "inactive" | "churned";
};

export type Document = {
  id: string;
  tenant_slug: string | null;
  organization_id: string | null;
  client_id: string | null;
  name: string;
  description: string | null;
  doc_type: string | null;
  file_key: string;
  file_url: string | null;
  file_name: string | null;
  file_size: number | null;
  mime_type: string | null;
  year: number | null;
  month: number | null;       // 1–12
  uploaded_by_name: string | null;
  uploaded_by_user_id: string | null;
  created_at: string;
  updated_at?: string;
};

export type ActivityLog = {
  id: number;
  actor_user_id: number | null;
  actor_name: string | null;
  actor_email: string | null;
  actor_role: string | null;
  actor_type: string | null;
  action_type: string;
  entity_type: string;
  entity_id: string | null;
  tenant_slug: string | null;
  organization_id: string | null;
  client_id: string | null;
  file_name: string | null;
  previous_value: string | null;
  new_value: string | null;
  metadata: Record<string, unknown> | null;
  ip_address: string | null;
  created_at: string;
  status: string;
};

// ─── Slug helper ──────────────────────────────────────────────────────────────

export function toClientSlug(name: string): string {
  return name
    .toLowerCase()
    .replace(/[^a-z0-9\s]/g, "")
    .trim()
    .replace(/\s+/g, "_");
}

export function sanitizeTenantSlug(raw: unknown): string {
  const input = typeof raw === "string" ? raw : raw == null ? "" : String(raw);

  let slug = input
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "_")
    .replace(/_+/g, "_")
    .replace(/^_+|_+$/g, "");

  if (!slug) slug = "tenant";
  if (/^[0-9]/.test(slug)) slug = `t_${slug}`;

  return slug;
}

// ─── Portal Users ─────────────────────────────────────────────────────────────

export async function getPortalUserByUid(uid: string): Promise<PortalUser | null> {
  const { data, error } = await supabase
    .from("portal_users")
    .select("*")
    .eq("supabase_uid", uid)
    .single();
  if (error || !data) return null;
  return data as PortalUser;
}

export async function getPortalUserById(id: number): Promise<PortalUser | null> {
  const { data, error } = await supabase
    .from("portal_users")
    .select("*")
    .eq("id", id)
    .maybeSingle();
  if (error || !data) return null;
  return data as PortalUser;
}

function normalizeEmailLike(value?: string | null): string {
  return String(value ?? "").trim().toLowerCase();
}

function isValidEmailLike(value: string): boolean {
  return /^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value);
}

function resolveDesignatedOwnerEmailFromTenantRow(tenant: Pick<PortalTenant, "email" | "contact_name">): string | null {
  const direct = normalizeEmailLike(tenant.email);
  if (direct && isValidEmailLike(direct)) return direct;

  const contact = normalizeEmailLike(tenant.contact_name);
  if (contact && isValidEmailLike(contact)) return contact;

  return null;
}

export function isDesignatedPrimaryBusinessOwnerForTenant(input: {
  tenant: Pick<PortalTenant, "email" | "contact_name">;
  memberEmail?: string | null;
}): boolean {
  const designatedEmail = resolveDesignatedOwnerEmailFromTenantRow(input.tenant);
  if (!designatedEmail) return false;
  return normalizeEmailLike(input.memberEmail) === designatedEmail;
}

export async function getPortalUserByEmail(email: string): Promise<PortalUser | null> {
  const normalized = (email || "").trim().toLowerCase();
  const { data, error } = await supabase
    .from("portal_users")
    .select("*")
    .ilike("email", normalized);
  if (error || !data || !data.length) return null;

  const rows = data as PortalUser[];
  const roleRank = (role: string | null | undefined) => {
    if (role === "admin") return 0;
    if (role === "accounting_manager") return 1;
    if (role === "tax_manager") return 2;
    if (role === "accountant") return 3;
    if (role === "client") return 9;
    return 8;
  };

  rows.sort((a, b) => {
    const aStatus = a.status ?? "active";
    const bStatus = b.status ?? "active";
    if (aStatus !== bStatus) return aStatus === "active" ? -1 : 1;

    const r = roleRank(a.role) - roleRank(b.role);
    if (r !== 0) return r;
    const aUpdated = new Date(a.updated_at || a.created_at || 0).getTime();
    const bUpdated = new Date(b.updated_at || b.created_at || 0).getTime();
    return bUpdated - aUpdated;
  });

  return rows[0] ?? null;
}

export async function upsertPortalUser(user: Partial<PortalUser> & { email: string }): Promise<PortalUser | null> {
  const { data, error } = await supabase
    .from("portal_users")
    .upsert(user, { onConflict: "email" })
    .select()
    .single();
  if (error) throw new Error(error.message);
  return data as PortalUser;
}

// ─── Portal Tenants ───────────────────────────────────────────────────────────

export async function getTenantBySlug(slug: string): Promise<PortalTenant | null> {
  const { data, error } = await supabase
    .from("portal_tenants")
    .select("*")
    .eq("slug", slug)
    .single();
  if (error || !data) return null;
  return data as PortalTenant;
}

export async function getAllPortalTenants(): Promise<PortalTenant[]> {
  const { data, error } = await supabase
    .from("portal_tenants")
    .select("*")
    .order("company_name");
  if (error) return [];
  return (data || []) as PortalTenant[];
}

export async function listActivePortalTenantsForValidationStrict(limit = 200): Promise<Array<{ slug: string; company_name: string }>> {
  const cappedLimit = Math.max(1, Math.min(Number(limit) || 200, 1000));
  const { data, error } = await supabase
    .from("portal_tenants")
    .select("slug, company_name, is_active")
    .eq("is_active", true)
    .neq("slug", "kynli_internal")
    .order("company_name", { ascending: true })
    .limit(cappedLimit);

  if (error) {
    throw new Error(error.message || "Failed to retrieve active tenants for validation.");
  }

  return ((data || []) as Array<Record<string, unknown>>)
    .map((row) => ({
      slug: sanitizeTenantSlug(String(row.slug ?? "")),
      company_name: String(row.company_name ?? row.slug ?? "").trim() || String(row.slug ?? ""),
    }))
    .filter((row) => !!row.slug);
}

export async function countActivePortalTenantsForValidationStrict(): Promise<number> {
  const { count, error } = await supabase
    .from("portal_tenants")
    .select("slug", { count: "exact", head: true })
    .eq("is_active", true)
    .neq("slug", "kynli_internal");

  if (error) {
    throw new Error(error.message || "Failed to count active tenants for validation.");
  }

  return Number(count || 0);
}

export async function upsertPortalTenant(tenant: Partial<PortalTenant> & { slug: string; company_name: string }): Promise<PortalTenant | null> {
  const { data, error } = await supabase
    .from("portal_tenants")
    .upsert(tenant, { onConflict: "slug" })
    .select()
    .single();
  if (error) throw new Error(error.message);
  return data as PortalTenant;
}

// ─── Tenant Lifecycle ────────────────────────────────────────────────────────

/**
 * Archive a tenant: marks as churned (is_churned=true, is_active=false).
 * The client's portal access is effectively disabled.
 */
export async function archiveTenant(slug: string): Promise<void> {
  const { error } = await supabase
    .from("portal_tenants")
    .update({ is_churned: true, is_active: false })
    .eq("slug", slug);
  if (error) throw new Error(error.message);
}

/**
 * Restore a churned tenant back to active.
 */
export async function restoreTenant(slug: string): Promise<void> {
  const { error } = await supabase
    .from("portal_tenants")
    .update({ is_churned: false, is_active: true })
    .eq("slug", slug);
  if (error) throw new Error(error.message);
}

/**
 * Hard delete a tenant row. Use with caution — irreversible.
 * Does NOT delete the per-client Supabase tables (data is preserved).
 */
export async function deleteTenant(slug: string): Promise<void> {
  const { error } = await supabase
    .from("portal_tenants")
    .delete()
    .eq("slug", slug);
  if (error) throw new Error(error.message);
}

// ─── Client Invite ───────────────────────────────────────────────────────────

const RESEND_API_URL = "https://api.resend.com/emails";

function getResendConfig() {
  const apiKey = process.env.RESEND_API_KEY ?? "";
  const fromEmail = process.env.RESEND_FROM_EMAIL ?? "Kynli Consulting <invite@kynliconsulting.com>";
  return { apiKey, fromEmail };
}

type InviteEmailVariant = "invite" | "access";

export async function sendWorkspaceAccessNotificationEmail(params: {
  email: string;
  workspaceName: string;
  portalOrigin?: string;
}): Promise<{ sent: boolean; error?: string }> {
  const email = String(params.email || "").trim().toLowerCase();
  if (!email) return { sent: false, error: "Missing recipient email" };

  const accessLink = `${resolvePortalOrigin(params.portalOrigin)}/login`;

  try {
    await sendKynliInviteEmail({
      to: email,
      companyName: params.workspaceName,
      inviteLink: accessLink,
      variant: "access",
    });
    return { sent: true };
  } catch (err) {
    const message = err instanceof Error ? err.message : "Notification send failed";
    return { sent: false, error: message };
  }
}

async function createPortalInviteRecord(params: {
  email: string;
  tenantSlug: string;
  supabaseLink: string;
  inviteType: "client" | "staff";
  createdBy?: string | null;
  expiresAt?: string;
}): Promise<{ inviteToken: string }> {
  const inviteToken = randomBytes(24).toString("base64url");
  const expiresAt = params.expiresAt ?? new Date(Date.now() + 1000 * 60 * 60 * 24 * 14).toISOString();

  const { error } = await supabase.from("portal_invites").insert({
    invite_token: inviteToken,
    email: params.email,
    tenant_slug: params.tenantSlug,
    supabase_link: params.supabaseLink,
    invite_type: params.inviteType,
    service_type: null,
    intended_portal_user_id: null,
    status: "pending",
    expires_at: expiresAt,
    created_by: params.createdBy ?? null,
  });

  if (error) {
    throw new Error(error.message || "Failed to create portal invite record");
  }

  return { inviteToken };
}

async function sendKynliInviteEmail(params: {
  to: string;
  companyName: string;
  inviteLink: string;
  variant: InviteEmailVariant;
}): Promise<void> {
  const { apiKey, fromEmail } = getResendConfig();

  if (!apiKey) {
    throw new Error("RESEND_API_KEY is not configured");
  }

  const { to, companyName, inviteLink, variant } = params;

  const isInvite = variant === "invite";
  const subject = isInvite
    ? "You’ve Been Invited to Kynli"
    : "Your Kynli Workspace Access Link";
  const heading = "You’ve Been Invited to Kynli";
  const intro = "You’ve been invited to join the secure workspace for your organization.";
  const contextLine = isInvite
    ? "Use the button below to accept your invitation and collaborate securely."
    : "Use the button below to access your workspace and continue collaborating securely.";
  const buttonLabel = isInvite ? "Accept Invitation" : "Open Workspace";

  const html = `
    <div style="font-family: Inter, -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif; max-width: 620px; margin: 0 auto; color: #E5E7EB; padding: 20px;">
      <div style="background: linear-gradient(180deg, #0F172A 0%, #0B1220 100%); border: 1px solid #1F2937; border-radius: 16px; overflow: hidden; box-shadow: 0 20px 45px rgba(0,0,0,0.35);">
        <div style="padding: 24px 24px 20px; border-bottom: 1px solid rgba(148,163,184,0.16);">
          <p style="margin: 0; font-size: 11px; letter-spacing: 0.08em; text-transform: uppercase; color: #94A3B8;">Kynli Consulting</p>
          <h2 style="margin: 10px 0 6px; font-size: 26px; line-height: 1.2; color: #F8FAFC;">${heading}</h2>
          <p style="margin: 0; font-size: 14px; line-height: 1.6; color: #CBD5E1;">${intro}</p>
        </div>

        <div style="padding: 22px 24px;">
          <div style="margin-bottom: 14px; display: inline-flex; align-items: center; gap: 8px; padding: 7px 10px; border-radius: 999px; background: rgba(56,189,248,0.12); border: 1px solid rgba(56,189,248,0.28); color: #BAE6FD; font-size: 12px;">
            Workspace: <strong style="color: #E0F2FE; font-weight: 600;">${companyName}</strong>
          </div>

          <p style="margin: 0 0 20px; font-size: 14px; line-height: 1.65; color: #CBD5E1;">${contextLine}</p>

          <a href="${inviteLink}" style="display: inline-block; background: linear-gradient(135deg, #14B8A6 0%, #06B6D4 100%); color: #042f2e; text-decoration: none; padding: 12px 18px; border-radius: 10px; font-weight: 700; font-size: 14px; box-shadow: 0 8px 20px rgba(6,182,212,0.35);">
            ${buttonLabel}
          </a>

          <p style="margin: 22px 0 6px; color: #94A3B8; font-size: 12px;">If the button doesn’t work, you can copy and paste this access link:</p>
          <p style="margin: 0; font-size: 12px; color: #64748B; word-break: break-all;">${inviteLink}</p>
        </div>
      </div>
    </div>
  `;

  const text = [
    subject,
    "",
    `Organization: ${companyName}`,
    intro,
    contextLine,
    "",
    `${buttonLabel}: ${inviteLink}`,
  ].join("\n");

  const response = await fetch(RESEND_API_URL, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${apiKey}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      from: fromEmail,
      to: [to],
      subject,
      html,
      text,
    }),
  });

  if (!response.ok) {
    const detail = await response.text().catch(() => "");
    throw new Error(`Resend send failed (${response.status} ${response.statusText})${detail ? `: ${detail}` : ""}`);
  }
}

/**
 * Generates a Supabase invite link and sends a branded email through Resend.
 * Returns { sent: true } on success.
 */
export async function inviteClientByEmail(
  email: string,
  workspaceName: string,
  tenantSlug: string,
  redirectTo: string,
  inviteeName?: string,
  portalOrigin?: string,
  options?: { returnInviteToken?: boolean },
): Promise<{ sent: boolean; error?: string; inviteToken?: string }> {
  const recipientName = inviteeName?.trim() || workspaceName;
  type GeneratedLinkResult = {
    user?: { id?: string | null } | null;
    properties?: {
      action_link?: string | null;
      email_otp?: string | null;
    } | null;
  };

  let linkData: GeneratedLinkResult | null = null;
  let emailVariant: InviteEmailVariant = "invite";

  // 1) Try invite link first (new users)
  {
    const { data, error } = await supabase.auth.admin.generateLink({
      type: "invite",
      email,
      options: {
        redirectTo,
        data: { name: recipientName, tenant_slug: tenantSlug },
      },
    });

    if (!error && data) {
      linkData = data;
      emailVariant = "invite";
      console.info("[inviteClientByEmail] new invite link generated", {
        linkTypeUsed: "invite",
        recipientEmail: email,
        redirectTo,
      });
    } else {
      const message = error?.message ?? "Invite link generation failed";
      const msg = message.toLowerCase();
      const isExistingUser =
        msg.includes("already") ||
        msg.includes("exists") ||
        msg.includes("registered") ||
        msg.includes("invitee already") ||
        msg.includes("user already");

      if (!isExistingUser) {
        console.error(`[inviteClientByEmail] generateLink(invite) failed for ${email}:`, message);
        return { sent: false, error: message };
      }

      console.info("[inviteClientByEmail] existing user detected", {
        email,
        tenantSlug,
        reason: message,
      });

      // 2) Existing users: fallback to magic link
      const { data: magicData, error: magicError } = await supabase.auth.admin.generateLink({
        type: "magiclink",
        email,
        options: {
          redirectTo,
        },
      });

      if (magicError || !magicData) {
        const magicMessage = magicError?.message ?? "Magic link generation failed";
        console.error(`[inviteClientByEmail] generateLink(magiclink) failed for ${email}:`, magicMessage);
        return { sent: false, error: magicMessage };
      }

      linkData = magicData;
      emailVariant = "access";
      console.info("[inviteClientByEmail] magic link generated", {
        linkTypeUsed: "magiclink",
        recipientEmail: email,
        redirectTo,
      });
    }
  }

  const inviteLink = linkData?.properties?.action_link || linkData?.properties?.email_otp || "";

  if (!inviteLink) {
    const errMsg = "Supabase generateLink did not return an action link";
    console.error(`[inviteClientByEmail] ${errMsg} for ${email}`);
    return { sent: false, error: errMsg };
  }

  let brandedInviteUrl = "";
  let createdInviteToken = "";

  // 3) Save branded invite record and derive branded URL for email
  try {
    const { inviteToken } = await createPortalInviteRecord({
      email,
      tenantSlug,
      supabaseLink: inviteLink,
      inviteType: "client",
    });
    createdInviteToken = inviteToken;
    brandedInviteUrl = getBrandedInviteUrl(inviteToken, portalOrigin);
    console.info("[inviteClientByEmail] portal_invites record created", {
      recipientEmail: email,
      tenantSlug,
      inviteTokenPreview: inviteToken.slice(0, 8),
      brandedInviteUrl,
      hasSupabaseLink: true,
    });
  } catch (err) {
    const message = err instanceof Error ? err.message : "Unknown portal_invites error";
    console.error("[inviteClientByEmail] portal_invites insert failure", { email, tenantSlug, error: message });
    return { sent: false, error: message };
  }

  // 4) Send branded email via Resend (no raw Supabase link in email body)
  try {
    await sendKynliInviteEmail({
      to: email,
      companyName: workspaceName,
      inviteLink: brandedInviteUrl,
      variant: emailVariant,
    });
    console.info("[inviteClientByEmail] Resend send success", {
      recipientEmail: email,
      redirectTo,
      linkTypeUsed: emailVariant === "invite" ? "invite" : "magiclink",
      resendSentSuccessfully: true,
    });
  } catch (err) {
    const message = err instanceof Error ? err.message : "Unknown Resend error";
    console.error("[inviteClientByEmail] Resend send failure", { email, tenantSlug, error: message });
    return { sent: false, error: message };
  }

  // 4) Mark invite metadata only after email send succeeds.
  // Preserve existing account linkage/flags for already-provisioned users.
  const existingPortalUser = await getPortalUserByEmail(email);
  const supabaseUid = linkData?.user?.id ?? existingPortalUser?.supabase_uid ?? null;
  const nowIso = new Date().toISOString();

  const portalUserUpsertPayload = {
    supabase_uid: supabaseUid,
    email,
    name: existingPortalUser?.name ?? recipientName,
    role: existingPortalUser?.role ?? "client",
    tenant_slug: existingPortalUser?.tenant_slug ?? tenantSlug,
    must_reset_password: existingPortalUser?.must_reset_password ?? false,
    invite_sent_at: nowIso,
    // IMPORTANT: do not regress accepted users back to pending when resending.
    invite_accepted: existingPortalUser?.invite_accepted ?? false,
  };

  let upsertError: any = null;

  ({ error: upsertError } = await supabase.from("portal_users").upsert(
    portalUserUpsertPayload,
    { onConflict: "email" },
  ));

  if (upsertError && (isMissingColumnError(upsertError, "invite_sent_at") || isMissingColumnError(upsertError, "invite_accepted"))) {
    // Backward-compatible fallback for schemas without invite tracking columns on portal_users
    const fallback = await supabase.from("portal_users").upsert(
      {
        supabase_uid: portalUserUpsertPayload.supabase_uid,
        email: portalUserUpsertPayload.email,
        name: portalUserUpsertPayload.name,
        role: portalUserUpsertPayload.role,
        tenant_slug: portalUserUpsertPayload.tenant_slug,
        must_reset_password: portalUserUpsertPayload.must_reset_password,
      },
      { onConflict: "email" },
    );

    upsertError = fallback.error ?? null;
  }

  if (upsertError) {
    return { sent: false, error: upsertError.message };
  }

  const { error: tenantUpdateError } = await supabase
    .from("portal_tenants")
    .update({ invite_sent_at: nowIso })
    .eq("slug", tenantSlug);

  if (tenantUpdateError) {
    return { sent: false, error: tenantUpdateError.message };
  }

  return {
    sent: true,
    inviteToken: options?.returnInviteToken ? (createdInviteToken || undefined) : undefined,
  };
}

export async function markInviteAccepted(email: string): Promise<void> {
  const acceptedUpdate = await supabase
    .from("portal_users")
    .update({ invite_accepted: true })
    .eq("email", email);

  if (acceptedUpdate.error && !isMissingColumnError(acceptedUpdate.error, "invite_accepted")) {
    console.warn("[markInviteAccepted] portal_users invite_accepted update failed", acceptedUpdate.error.message);
  }

  // Also mark on tenant record (best-effort)
  const { data: user } = await supabase
    .from("portal_users")
    .select("tenant_slug")
    .eq("email", email)
    .single();
  if (user?.tenant_slug) {
    await supabase
      .from("portal_tenants")
      .update({ invite_accepted: true })
      .eq("slug", user.tenant_slug);
  }
}

// ─── Financials ───────────────────────────────────────────────────────────────

export async function getFinancials(slug: string, year: number, month?: number): Promise<Financial[]> {
  let query = supabase
    .from(`${slug}_financials`)
    .select("*")
    .eq("year", year)
    .order("month");
  if (month !== undefined) {
    query = query.eq("month", month);
  }
  const { data, error } = await query;
  if (error) return [];
  return (data || []).map((r: Record<string, unknown>) => ({
    ...r,
    revenue: parseFloat(r.revenue as string),
    budget_revenue: parseFloat(r.budget_revenue as string),
    expenses: parseFloat(r.expenses as string),
    budget_expenses: parseFloat(r.budget_expenses as string),
    net_profit: parseFloat(r.net_profit as string),
    net_profit_margin: parseFloat(r.net_profit_margin as string),
    cogs_actual: r.cogs_actual == null ? 0 : parseFloat(r.cogs_actual as string),
    cogs_budget: r.cogs_budget == null ? null : parseFloat(r.cogs_budget as string),
    other_income_actual: r.other_income_actual == null ? 0 : parseFloat(r.other_income_actual as string),
    other_income_budget: r.other_income_budget == null ? null : parseFloat(r.other_income_budget as string),
    other_expense_actual: r.other_expense_actual == null ? 0 : parseFloat(r.other_expense_actual as string),
    other_expense_budget: r.other_expense_budget == null ? null : parseFloat(r.other_expense_budget as string),
    source_import_id: r.source_import_id == null ? null : String(r.source_import_id),
    source_document_id: r.source_document_id == null ? null : String(r.source_document_id),
  })) as Financial[];
}

export type FinancialPeriod = {
  year: number;
  month: number;
};

export type FinancialCorePeriod = {
  year: number;
  month: number;
  revenue: number;
  expenses: number;
  cogs_actual: number;
  other_income_actual: number;
  other_expense_actual: number;
  net_profit: number;
};

export type FinancialLineItemAmount = {
  year: number;
  month: number;
  amount: number;
};

export type FinancialValidationDataIssue = {
  year: number;
  month: number;
  reasonCode:
    | "missing_required_field"
    | "invalid_required_field"
    | "invalid_period_coordinates"
    | "invalid_line_item_amount";
  field?: "revenue" | "expenses" | "net_profit" | "amount";
  source: "financials" | "line_items";
};

export type FinancialCorePeriodsValidationResult = {
  periods: FinancialCorePeriod[];
  invalidPeriods: FinancialValidationDataIssue[];
  optionalFieldsCompatMode: "standard" | "legacy_missing_optional_columns";
};

export type FinancialLineItemsValidationResult = {
  lineItems: FinancialLineItemAmount[];
  invalidPeriods: FinancialValidationDataIssue[];
};

export type FinancialValidationCoverageMode =
  | "current_year_only"
  | "include_previous_years"
  | "custom_start_month";

export type FinancialValidationSettings = {
  tenant_slug: string;
  coverage_mode: FinancialValidationCoverageMode;
  custom_start_year: number | null;
  custom_start_month: number | null;
  created_at?: string;
  updated_at?: string;
};

export type FinancialValidationSettingsResolved = {
  settings: FinancialValidationSettings;
  isDefault: boolean;
};

export const DEFAULT_FINANCIAL_VALIDATION_COVERAGE_MODE: FinancialValidationCoverageMode = "current_year_only";

function normalizeFinancialPeriods(rows: Array<Record<string, unknown>>): FinancialPeriod[] {
  const seen = new Set<string>();
  const periods: FinancialPeriod[] = [];

  for (const row of rows) {
    const year = Number(row.year);
    const month = Number(row.month);
    if (!Number.isFinite(year) || !Number.isFinite(month) || month < 1 || month > 12) continue;
    const key = `${year}-${month}`;
    if (seen.has(key)) continue;
    seen.add(key);
    periods.push({ year, month });
  }

  return periods;
}

export async function listFinancialPeriods(slug: string): Promise<FinancialPeriod[]> {
  const { data, error } = await supabase
    .from(`${slug}_financials`)
    .select("year,month")
    .order("year", { ascending: true })
    .order("month", { ascending: true });

  if (error) return [];
  return normalizeFinancialPeriods((data || []) as Array<Record<string, unknown>>);
}

export async function listFinancialPeriodsStrict(slug: string): Promise<FinancialPeriod[]> {
  const { data, error } = await supabase
    .from(`${slug}_financials`)
    .select("year,month")
    .order("year", { ascending: true })
    .order("month", { ascending: true });

  if (error) {
    throw new Error(error.message || "Failed to load financial periods.");
  }

  return normalizeFinancialPeriods((data || []) as Array<Record<string, unknown>>);
}

function parseStrictNumericField(
  row: Record<string, unknown>,
  field: string,
): { ok: true; value: number } | { ok: false; reason: "missing" | "invalid" } {
  const raw = row[field];
  if (raw == null || raw === "") {
    return { ok: false, reason: "missing" };
  }
  const parsed = typeof raw === "number" ? raw : Number(String(raw));
  if (!Number.isFinite(parsed)) {
    return { ok: false, reason: "invalid" };
  }
  return { ok: true, value: parsed };
}

function parseOptionalLegacyNumericField(row: Record<string, unknown>, field: string): number {
  const raw = row[field];
  if (raw == null || raw === "") return 0;
  const parsed = typeof raw === "number" ? raw : Number(String(raw));
  if (!Number.isFinite(parsed)) {
    throw new Error(`Invalid optional numeric field: ${field}`);
  }
  return parsed;
}

function normalizeFinancialCorePeriodsWithIssues(
  rows: Array<Record<string, unknown>>,
  optionalFieldMode: "standard" | "legacy_missing_optional_columns",
): FinancialCorePeriodsValidationResult {
  const seen = new Set<string>();
  const periods: FinancialCorePeriod[] = [];
  const invalidPeriods: FinancialValidationDataIssue[] = [];

  for (const row of rows) {
    const year = Number(row.year);
    const month = Number(row.month);

    if (!Number.isInteger(year) || !Number.isInteger(month) || month < 1 || month > 12) {
      invalidPeriods.push({
        year: Number.isInteger(year) ? year : 0,
        month: Number.isInteger(month) ? month : 0,
        reasonCode: "invalid_period_coordinates",
        source: "financials",
      });
      continue;
    }

    const key = `${year}-${month}`;
    if (seen.has(key)) continue;
    seen.add(key);

    const revenue = parseStrictNumericField(row, "revenue");
    if (!revenue.ok) {
      invalidPeriods.push({
        year,
        month,
        reasonCode: revenue.reason === "missing" ? "missing_required_field" : "invalid_required_field",
        field: "revenue",
        source: "financials",
      });
      continue;
    }

    const expenses = parseStrictNumericField(row, "expenses");
    if (!expenses.ok) {
      invalidPeriods.push({
        year,
        month,
        reasonCode: expenses.reason === "missing" ? "missing_required_field" : "invalid_required_field",
        field: "expenses",
        source: "financials",
      });
      continue;
    }

    const netProfit = parseStrictNumericField(row, "net_profit");
    if (!netProfit.ok) {
      invalidPeriods.push({
        year,
        month,
        reasonCode: netProfit.reason === "missing" ? "missing_required_field" : "invalid_required_field",
        field: "net_profit",
        source: "financials",
      });
      continue;
    }

    let cogsActual: number;
    let otherIncomeActual: number;
    let otherExpenseActual: number;

    try {
      if (optionalFieldMode === "legacy_missing_optional_columns") {
        cogsActual = 0;
        otherIncomeActual = 0;
        otherExpenseActual = 0;
      } else {
        cogsActual = parseOptionalLegacyNumericField(row, "cogs_actual");
        otherIncomeActual = parseOptionalLegacyNumericField(row, "other_income_actual");
        otherExpenseActual = parseOptionalLegacyNumericField(row, "other_expense_actual");
      }
    } catch {
      invalidPeriods.push({
        year,
        month,
        reasonCode: "invalid_required_field",
        source: "financials",
      });
      continue;
    }

    periods.push({
      year,
      month,
      revenue: revenue.value,
      expenses: expenses.value,
      cogs_actual: cogsActual,
      other_income_actual: otherIncomeActual,
      other_expense_actual: otherExpenseActual,
      net_profit: netProfit.value,
    });
  }

  periods.sort((a, b) => (a.year - b.year) || (a.month - b.month));
  return {
    periods,
    invalidPeriods,
    optionalFieldsCompatMode: optionalFieldMode,
  };
}

export async function listFinancialCorePeriodsStrict(slug: string): Promise<FinancialCorePeriodsValidationResult> {
  const tableName = `${slug}_financials`;
  const primary = await supabase
    .from(tableName)
    .select("year,month,revenue,expenses,cogs_actual,other_income_actual,other_expense_actual,net_profit")
    .order("year", { ascending: true })
    .order("month", { ascending: true });

  if (!primary.error) {
    return normalizeFinancialCorePeriodsWithIssues((primary.data || []) as Array<Record<string, unknown>>, "standard");
  }

  const code = (primary.error as any)?.code;
  if (code === "42703") {
    // Legacy compatibility: optional extension fields may not exist in older tenant tables.
    const legacy = await supabase
      .from(tableName)
      .select("year,month,revenue,expenses,net_profit")
      .order("year", { ascending: true })
      .order("month", { ascending: true });

    if (legacy.error) {
      throw new Error(legacy.error.message || "Failed to load legacy financial period totals.");
    }

    return normalizeFinancialCorePeriodsWithIssues((legacy.data || []) as Array<Record<string, unknown>>, "legacy_missing_optional_columns");
  }

  throw new Error(primary.error.message || "Failed to load financial period totals.");
}

function normalizeLineItemAmountsWithIssues(rows: Array<Record<string, unknown>>): FinancialLineItemsValidationResult {
  const lineItems: FinancialLineItemAmount[] = [];
  const invalidPeriods: FinancialValidationDataIssue[] = [];

  for (const row of rows) {
    const year = Number(row.year);
    const month = Number(row.month);
    if (!Number.isInteger(year) || !Number.isInteger(month) || month < 1 || month > 12) {
      invalidPeriods.push({
        year: Number.isInteger(year) ? year : 0,
        month: Number.isInteger(month) ? month : 0,
        reasonCode: "invalid_period_coordinates",
        source: "line_items",
      });
      continue;
    }

    const amount = parseStrictNumericField(row, "amount");
    if (!amount.ok) {
      invalidPeriods.push({
        year,
        month,
        reasonCode: "invalid_line_item_amount",
        field: "amount",
        source: "line_items",
      });
      continue;
    }

    lineItems.push({ year, month, amount: amount.value });
  }

  return { lineItems, invalidPeriods };
}

export async function listLineItemAmountsByYearStrict(slug: string, year: number): Promise<FinancialLineItemsValidationResult> {
  const { data, error } = await supabase
    .from(`${slug}_line_items`)
    .select("year,month,amount")
    .eq("year", year)
    .order("month", { ascending: true });

  if (error) {
    throw new Error(error.message || "Failed to load line items for validation.");
  }

  return normalizeLineItemAmountsWithIssues((data || []) as Array<Record<string, unknown>>);
}

function normalizeFinancialValidationSettingsRow(
  tenantSlug: string,
  row: Record<string, unknown> | null,
): FinancialValidationSettingsResolved {
  const defaultSettings: FinancialValidationSettings = {
    tenant_slug: sanitizeTenantSlug(tenantSlug),
    coverage_mode: DEFAULT_FINANCIAL_VALIDATION_COVERAGE_MODE,
    custom_start_year: null,
    custom_start_month: null,
  };

  if (!row) {
    return { settings: defaultSettings, isDefault: true };
  }

  const modeRaw = String(row.coverage_mode ?? "").trim();
  const allowedModes = new Set<FinancialValidationCoverageMode>([
    "current_year_only",
    "include_previous_years",
    "custom_start_month",
  ]);

  const coverage_mode: FinancialValidationCoverageMode = allowedModes.has(modeRaw as FinancialValidationCoverageMode)
    ? (modeRaw as FinancialValidationCoverageMode)
    : DEFAULT_FINANCIAL_VALIDATION_COVERAGE_MODE;

  const custom_start_year = row.custom_start_year == null ? null : Number(row.custom_start_year);
  const custom_start_month = row.custom_start_month == null ? null : Number(row.custom_start_month);

  return {
    settings: {
      tenant_slug: sanitizeTenantSlug(String(row.tenant_slug ?? tenantSlug)),
      coverage_mode,
      custom_start_year: Number.isInteger(custom_start_year) ? custom_start_year : null,
      custom_start_month: Number.isInteger(custom_start_month) ? custom_start_month : null,
      created_at: row.created_at == null ? undefined : String(row.created_at),
      updated_at: row.updated_at == null ? undefined : String(row.updated_at),
    },
    isDefault: false,
  };
}

export async function getFinancialValidationSettings(tenantSlug: string): Promise<FinancialValidationSettingsResolved> {
  const sanitizedSlug = sanitizeTenantSlug(tenantSlug);
  const { data, error } = await supabase
    .from("financial_validation_settings")
    .select("tenant_slug, coverage_mode, custom_start_year, custom_start_month, created_at, updated_at")
    .eq("tenant_slug", sanitizedSlug)
    .maybeSingle();

  if (error) {
    throw new Error(error.message || "Failed to retrieve financial validation settings.");
  }

  return normalizeFinancialValidationSettingsRow(sanitizedSlug, (data as Record<string, unknown> | null));
}

export async function upsertFinancialValidationSettings(
  input: {
    tenant_slug: string;
    coverage_mode: FinancialValidationCoverageMode;
    custom_start_year?: number | null;
    custom_start_month?: number | null;
  },
): Promise<FinancialValidationSettings> {
  const tenant_slug = sanitizeTenantSlug(input.tenant_slug);
  const coverage_mode = input.coverage_mode;

  const custom_start_year = coverage_mode === "custom_start_month"
    ? (input.custom_start_year ?? null)
    : null;
  const custom_start_month = coverage_mode === "custom_start_month"
    ? (input.custom_start_month ?? null)
    : null;

  const payload = {
    tenant_slug,
    coverage_mode,
    custom_start_year,
    custom_start_month,
    updated_at: new Date().toISOString(),
  };

  const { data, error } = await supabase
    .from("financial_validation_settings")
    .upsert(payload, { onConflict: "tenant_slug" })
    .select("tenant_slug, coverage_mode, custom_start_year, custom_start_month, created_at, updated_at")
    .single();

  if (error) {
    throw new Error(error.message || "Failed to save financial validation settings.");
  }

  const normalized = normalizeFinancialValidationSettingsRow(tenant_slug, (data as Record<string, unknown> | null));
  return normalized.settings;
}

export async function upsertFinancial(slug: string, data: Omit<Financial, "id">): Promise<void> {
  if (!/^[a-z0-9_]+$/.test(slug)) {
    throw new Error(`Invalid slug: "${slug}".`);
  }

  await supabase.rpc("exec_sql", {
    sql: `
      ALTER TABLE IF EXISTS ${slug}_financials
        ADD COLUMN IF NOT EXISTS cogs_actual NUMERIC(15,2) NOT NULL DEFAULT 0,
        ADD COLUMN IF NOT EXISTS cogs_budget NUMERIC(15,2),
        ADD COLUMN IF NOT EXISTS other_income_actual NUMERIC(15,2) NOT NULL DEFAULT 0,
        ADD COLUMN IF NOT EXISTS other_income_budget NUMERIC(15,2),
        ADD COLUMN IF NOT EXISTS other_expense_actual NUMERIC(15,2) NOT NULL DEFAULT 0,
        ADD COLUMN IF NOT EXISTS other_expense_budget NUMERIC(15,2),
        ADD COLUMN IF NOT EXISTS source_import_id UUID,
        ADD COLUMN IF NOT EXISTS source_document_id UUID;
    `,
  });

  const { error } = await supabase
    .from(`${slug}_financials`)
    .upsert(data, { onConflict: "year,month" });
  if (error) throw new Error(error.message);
}

export async function updateFinancialSummary(slug: string, year: number, month: number, summary: string): Promise<void> {
  const { error } = await supabase
    .from(`${slug}_financials`)
    .update({ summary })
    .eq("year", year)
    .eq("month", month);
  if (error) throw new Error(error.message);
}

export async function updateFinancialSourceReferences(
  slug: string,
  year: number,
  month: number,
  refs: { source_import_id: string | null; source_document_id: string | null },
): Promise<void> {
  if (!/^[a-z0-9_]+$/.test(slug)) {
    throw new Error(`Invalid slug: "${slug}".`);
  }

  await supabase.rpc("exec_sql", {
    sql: `
      ALTER TABLE IF EXISTS ${slug}_financials
        ADD COLUMN IF NOT EXISTS source_import_id UUID,
        ADD COLUMN IF NOT EXISTS source_document_id UUID;
    `,
  });

  const { error } = await supabase
    .from(`${slug}_financials`)
    .update({
      source_import_id: refs.source_import_id,
      source_document_id: refs.source_document_id,
    })
    .eq("year", year)
    .eq("month", month);

  if (error) throw new Error(error.message);
}

// ─── Line Items ───────────────────────────────────────────────────────────────

export async function getLineItems(slug: string, year: number, month: number): Promise<LineItem[]> {
  const { data, error } = await supabase
    .from(`${slug}_line_items`)
    .select("*")
    .eq("year", year)
    .eq("month", month)
    .order("type")
    .order("amount", { ascending: false });
  if (error) return [];
  return (data || []).map((r: Record<string, unknown>) => ({ ...r, amount: parseFloat(r.amount as string) })) as LineItem[];
}

export async function getLineItemsByYear(slug: string, year: number): Promise<LineItem[]> {
  const { data, error } = await supabase
    .from(`${slug}_line_items`)
    .select("*")
    .eq("year", year)
    .order("month")
    .order("type")
    .order("amount", { ascending: false });
  if (error) return [];
  return (data || []).map((r: Record<string, unknown>) => ({ ...r, amount: parseFloat(r.amount as string) })) as LineItem[];
}

export async function insertLineItem(slug: string, item: Omit<LineItem, "id" | "created_at">): Promise<void> {
  const { error } = await supabase.from(`${slug}_line_items`).insert(item);
  if (error) throw new Error(error.message);
}

export async function deleteLineItemsForPeriod(slug: string, year: number, month: number): Promise<void> {
  if (!/^[a-z0-9_]+$/.test(slug)) {
    throw new Error("Invalid tenant slug for line item deletion.");
  }

  const table = `${slug}_line_items`;
  const { error } = await supabase
    .from(table)
    .delete()
    .eq("year", year)
    .eq("month", month);

  if (error) throw new Error(error.message);
}

export async function deleteFinancialPeriod(slug: string, year: number, month: number): Promise<void> {
  if (!/^[a-z0-9_]+$/.test(slug)) {
    throw new Error("Invalid tenant slug for financial period deletion.");
  }

  const table = `${slug}_financials`;
  const { error } = await supabase
    .from(table)
    .delete()
    .eq("year", year)
    .eq("month", month);

  if (error) throw new Error(error.message);
}

export async function replaceLineItemsForPeriod(
  slug: string,
  year: number,
  month: number,
  items: Array<{ type: "income" | "expense"; label: string; amount: number; budget_amount: number | null }>,
): Promise<void> {
  if (!/^[a-z0-9_]+$/.test(slug)) {
    throw new Error("Invalid tenant slug for line item replacement.");
  }

  await supabase.rpc("exec_sql", {
    sql: `
      ALTER TABLE IF EXISTS ${slug}_line_items
        ADD COLUMN IF NOT EXISTS budget_amount NUMERIC(15,2);
      ALTER TABLE IF EXISTS ${slug}_line_items
        ADD COLUMN IF NOT EXISTS category TEXT;
    `,
  });

  const table = `${slug}_line_items`;

  const { error: deleteError } = await supabase
    .from(table)
    .delete()
    .eq("year", year)
    .eq("month", month);
  if (deleteError) throw new Error(deleteError.message);

  if (!items.length) return;

  const rows = items.map((item) => ({
    year,
    month,
    type: item.type,
    label: item.label,
    category: item.label,
    amount: item.amount,
    budget_amount: item.budget_amount,
  }));

  const { error: insertError } = await supabase
    .from(table)
    .insert(rows);
  if (insertError) throw new Error(insertError.message);
}

// ─── Documents ────────────────────────────────────────────────────────────────

const DOCUMENTS_METADATA_TABLE = "documents_metadata";
const DOCUMENT_FOLDERS_TABLE = "portal_document_folders";

export type DocumentFolder = {
  id: number;
  tenant_slug: string | null;
  parent_folder_id: number | null;
  name: string;
  full_path: string;
  created_by_user_id: string | null;
  created_at: string;
  updated_at: string;
};

export async function getDocuments(
  slug: string,
  year?: number,
  month?: number,
  docType?: string,
): Promise<Document[]> {
  const tenantSlug = sanitizeTenantSlug(slug);

  let query = supabase
    .from(DOCUMENTS_METADATA_TABLE)
    .select("*")
    .eq("tenant_slug", tenantSlug)
    .order("created_at", { ascending: false });

  if (year !== undefined) query = query.eq("year", year);
  if (month !== undefined) query = query.eq("month", month);
  if (docType && docType !== "All Types") query = query.eq("doc_type", docType);

  const { data, error } = await query;
  if (error) {
    console.error(`[getDocuments] ${tenantSlug}:`, error.message);
    return [];
  }

  return (data || []) as Document[];
}

export async function getDocumentsByUploader(
  uploadedByUserId: string | number,
  year?: number,
  month?: number,
  docType?: string,
  tenantSlugs?: string[],
  options?: { tenantIsNullOnly?: boolean },
): Promise<Document[]> {
  const userId = String(uploadedByUserId);

  let query = supabase
    .from(DOCUMENTS_METADATA_TABLE)
    .select("*")
    .eq("uploaded_by_user_id", userId)
    .order("created_at", { ascending: false });

  if (options?.tenantIsNullOnly) {
    query = query.is("tenant_slug", null);
  } else if (tenantSlugs && tenantSlugs.length > 0) {
    query = query.in("tenant_slug", tenantSlugs.map((s) => sanitizeTenantSlug(s)));
  }

  if (year !== undefined) query = query.eq("year", year);
  if (month !== undefined) query = query.eq("month", month);
  if (docType && docType !== "All Types") query = query.eq("doc_type", docType);

  const { data, error } = await query;
  if (error) {
    console.error(`[getDocumentsByUploader] ${userId}:`, error.message);
    return [];
  }

  return (data || []) as Document[];
}

export async function insertDocument(
  slug: string | null,
  doc: Omit<Document, "id" | "tenant_slug" | "created_at" | "updated_at">,
): Promise<Document> {
  const tenantSlug = slug ? sanitizeTenantSlug(slug) : null;

  let resolvedOrganizationId = doc.organization_id != null ? String(doc.organization_id) : null;
  if (!resolvedOrganizationId && tenantSlug) {
    const tenant = await getTenantBySlug(tenantSlug);
    resolvedOrganizationId = tenant?.id != null ? String(tenant.id) : null;

    if (!resolvedOrganizationId) {
      console.warn("[insertDocument] organization_id unresolved; inserting null", {
        tenantSlug,
      });
    }
  }

  const insertPayload = {
    tenant_slug: tenantSlug,
    organization_id: resolvedOrganizationId,
    client_id: doc.client_id ?? null,
    name: doc.name,
    description: doc.description ?? null,
    doc_type: doc.doc_type ?? null,
    file_key: doc.file_key,
    file_url: doc.file_url ?? null,
    file_name: doc.file_name ?? null,
    file_size: doc.file_size ?? null,
    mime_type: doc.mime_type ?? null,
    year: doc.year ?? null,
    month: doc.month ?? null,
    uploaded_by_name: doc.uploaded_by_name ?? null,
    uploaded_by_user_id: doc.uploaded_by_user_id != null ? String(doc.uploaded_by_user_id) : null,
    updated_at: new Date().toISOString(),
  };

  console.info("[insertDocument] inserting documents_metadata row", {
    tenantSlug,
    resolvedOrganizationId,
    insertPayload,
    clientUsed: "server/supabase.ts::supabase(service-role)",
    serviceRoleKeyExists: Boolean(SUPABASE_SERVICE_KEY),
    serviceRoleKeyLooksValid: isLikelyServiceRoleKey(SUPABASE_SERVICE_KEY),
  });

  const { data, error } = await supabase
    .from(DOCUMENTS_METADATA_TABLE)
    .insert(insertPayload)
    .select()
    .single();

  if (error) {
    console.error("[insertDocument] insert failed", {
      tenantSlug,
      error: error.message,
      code: error.code,
      details: error.details,
      hint: error.hint,
      clientUsed: "server/supabase.ts::supabase(service-role)",
      serviceRoleKeyExists: Boolean(SUPABASE_SERVICE_KEY),
      serviceRoleKeyLooksValid: isLikelyServiceRoleKey(SUPABASE_SERVICE_KEY),
    });

    const enrichedMessage = [
      error.message,
      error.code ? `code=${error.code}` : null,
      error.details ? `details=${error.details}` : null,
      error.hint ? `hint=${error.hint}` : null,
    ]
      .filter(Boolean)
      .join(" | ");

    throw new Error(enrichedMessage || "Unknown documents_metadata insert error");
  }
  return data as Document;
}

async function removeDocumentFiles(fileKeys: string[]): Promise<void> {
  const keys = fileKeys.filter((k) => typeof k === "string" && k.length > 0);
  if (keys.length === 0) return;

  const bucket = process.env.SUPABASE_STORAGE_BUCKET || "documents";
  const { error } = await supabase.storage.from(bucket).remove(keys);
  if (error) {
    throw new Error(`Failed to remove document file(s) from storage: ${error.message}`);
  }
}

export async function deleteDocuments(slug: string, ids: Array<string | number>): Promise<{ deleted: number }> {
  const tenantSlug = sanitizeTenantSlug(slug);
  const normalizedIds = ids.map((id) => String(id));

  if (normalizedIds.length === 0) return { deleted: 0 };

  const { data: rows, error: lookupError } = await supabase
    .from(DOCUMENTS_METADATA_TABLE)
    .select("id, file_key")
    .eq("tenant_slug", tenantSlug)
    .in("id", normalizedIds);

  if (lookupError) throw new Error(lookupError.message);

  const foundRows = (rows || []) as Array<{ id: string; file_key: string | null }>;
  const foundIds = foundRows.map((r) => r.id);

  if (foundIds.length === 0) return { deleted: 0 };

  await removeDocumentFiles(foundRows.map((r) => r.file_key ?? ""));

  const { error: deleteError } = await supabase
    .from(DOCUMENTS_METADATA_TABLE)
    .delete()
    .eq("tenant_slug", tenantSlug)
    .in("id", foundIds);

  if (deleteError) throw new Error(deleteError.message);

  return { deleted: foundIds.length };
}

export async function deleteDocument(slug: string, id: string | number): Promise<void> {
  await deleteDocuments(slug, [id]);
}

export async function deleteDocumentsByUploader(
  uploaderUserId: string | number,
  ids: Array<string | number>,
): Promise<{ deleted: number }> {
  const normalizedIds = ids.map((id) => String(id));
  if (normalizedIds.length === 0) return { deleted: 0 };

  const { data: rows, error: lookupError } = await supabase
    .from(DOCUMENTS_METADATA_TABLE)
    .select("id, file_key")
    .is("tenant_slug", null)
    .eq("uploaded_by_user_id", String(uploaderUserId))
    .in("id", normalizedIds);

  if (lookupError) throw new Error(lookupError.message);

  const foundRows = (rows || []) as Array<{ id: string; file_key: string | null }>;
  const foundIds = foundRows.map((r) => r.id);
  if (foundIds.length === 0) return { deleted: 0 };

  await removeDocumentFiles(foundRows.map((r) => r.file_key ?? ""));

  const { error: deleteError } = await supabase
    .from(DOCUMENTS_METADATA_TABLE)
    .delete()
    .is("tenant_slug", null)
    .eq("uploaded_by_user_id", String(uploaderUserId))
    .in("id", foundIds);

  if (deleteError) throw new Error(deleteError.message);

  return { deleted: foundIds.length };
}

export async function updateDocumentType(
  slug: string,
  id: string | number,
  docType: string,
): Promise<Document> {
  const tenantSlug = sanitizeTenantSlug(slug);

  const { data, error } = await supabase
    .from(DOCUMENTS_METADATA_TABLE)
    .update({ doc_type: docType, updated_at: new Date().toISOString() })
    .eq("tenant_slug", tenantSlug)
    .eq("id", String(id))
    .select("*")
    .single();

  if (error || !data) {
    console.error("[updateDocumentType] failed", {
      tenantSlug,
      id: String(id),
      docType,
      error: error?.message,
      code: (error as any)?.code,
      details: (error as any)?.details,
      hint: (error as any)?.hint,
    });
    throw new Error(error?.message || "Failed to update document category");
  }

  return data as Document;
}

export async function updateDocumentDate(
  slug: string,
  id: string | number,
  year: number,
  month: number | null,
): Promise<Document> {
  const tenantSlug = sanitizeTenantSlug(slug);

  const { data, error } = await supabase
    .from(DOCUMENTS_METADATA_TABLE)
    .update({ year, month, updated_at: new Date().toISOString() })
    .eq("tenant_slug", tenantSlug)
    .eq("id", String(id))
    .select("*")
    .single();

  if (error || !data) {
    console.error("[updateDocumentDate] failed", {
      tenantSlug,
      id: String(id),
      year,
      month,
      error: error?.message,
      code: (error as any)?.code,
      details: (error as any)?.details,
      hint: (error as any)?.hint,
    });
    throw new Error(error?.message || "Failed to update document date");
  }

  return data as Document;
}

export async function updateDocumentFileName(
  slug: string,
  id: string | number,
  fileName: string,
): Promise<Document> {
  const tenantSlug = sanitizeTenantSlug(slug);

  const { data, error } = await supabase
    .from(DOCUMENTS_METADATA_TABLE)
    .update({ file_name: fileName, updated_at: new Date().toISOString() })
    .eq("tenant_slug", tenantSlug)
    .eq("id", String(id))
    .select("*")
    .single();

  if (error || !data) {
    console.error("[updateDocumentFileName] failed", {
      tenantSlug,
      id: String(id),
      fileName,
      error: error?.message,
      code: (error as any)?.code,
      details: (error as any)?.details,
      hint: (error as any)?.hint,
    });
    throw new Error(error?.message || "Failed to update document file name");
  }

  return data as Document;
}

export async function listDocumentFolders(tenantSlug: string | null): Promise<DocumentFolder[]> {
  let query = supabase
    .from(DOCUMENT_FOLDERS_TABLE)
    .select("*")
    .order("name", { ascending: true });

  if (tenantSlug) query = query.eq("tenant_slug", sanitizeTenantSlug(tenantSlug));
  else query = query.is("tenant_slug", null);

  const { data, error } = await query;
  if (error) {
    console.error("[listDocumentFolders] failed", { tenantSlug, error: error.message });
    return [];
  }
  return (data || []) as DocumentFolder[];
}

export async function createDocumentFolder(input: {
  tenantSlug: string | null;
  parentFolderId?: number | null;
  name: string;
  createdByUserId?: string | null;
}): Promise<DocumentFolder> {
  const tenantSlug = input.tenantSlug ? sanitizeTenantSlug(input.tenantSlug) : null;
  const folderName = String(input.name || "").trim();
  if (!folderName) throw new Error("Folder name is required");

  let parentPath = "";
  if (input.parentFolderId != null) {
    const { data: parent, error: parentErr } = await supabase
      .from(DOCUMENT_FOLDERS_TABLE)
      .select("id, tenant_slug, full_path")
      .eq("id", Number(input.parentFolderId))
      .maybeSingle();

    if (parentErr) throw new Error(parentErr.message);
    if (!parent) throw new Error("Parent folder not found");

    const parentTenant = (parent as any).tenant_slug ? sanitizeTenantSlug(String((parent as any).tenant_slug)) : null;
    if (parentTenant !== tenantSlug) throw new Error("Parent folder tenant mismatch");

    parentPath = String((parent as any).full_path || "");
  }

  const fullPath = parentPath ? `${parentPath}/${folderName}` : folderName;

  let existingQuery = supabase
    .from(DOCUMENT_FOLDERS_TABLE)
    .select("*")
    .ilike("name", folderName)
    .limit(1);

  if (tenantSlug) existingQuery = existingQuery.eq("tenant_slug", tenantSlug);
  else existingQuery = existingQuery.is("tenant_slug", null);

  if (input.parentFolderId != null) existingQuery = existingQuery.eq("parent_folder_id", Number(input.parentFolderId));
  else existingQuery = existingQuery.is("parent_folder_id", null);

  const { data: existing, error: existingErr } = await existingQuery.maybeSingle();
  if (existingErr) throw new Error(existingErr.message);
  if (existing) return existing as DocumentFolder;

  const { data, error } = await supabase
    .from(DOCUMENT_FOLDERS_TABLE)
    .insert({
      tenant_slug: tenantSlug,
      parent_folder_id: input.parentFolderId ?? null,
      name: folderName,
      full_path: fullPath,
      created_by_user_id: input.createdByUserId ?? null,
      updated_at: new Date().toISOString(),
    })
    .select("*")
    .single();

  if (error || !data) {
    throw new Error(error?.message || "Failed to create folder");
  }

  return data as DocumentFolder;
}

export async function getDocumentFolderById(id: number): Promise<DocumentFolder | null> {
  const { data, error } = await supabase
    .from(DOCUMENT_FOLDERS_TABLE)
    .select("*")
    .eq("id", Number(id))
    .maybeSingle();

  if (error) {
    console.error("[getDocumentFolderById] failed", { id, error: error.message });
    return null;
  }

  return (data as DocumentFolder | null) ?? null;
}

export async function countChildFolders(folderId: number): Promise<number> {
  const { count, error } = await supabase
    .from(DOCUMENT_FOLDERS_TABLE)
    .select("id", { count: "exact", head: true })
    .eq("parent_folder_id", Number(folderId));

  if (error) {
    console.error("[countChildFolders] failed", { folderId, error: error.message });
    throw new Error(error.message);
  }

  return Number(count ?? 0);
}

export async function countDocumentsInFolderPath(tenantSlug: string | null, folderPath: string): Promise<number> {
  const sanitized = tenantSlug ? sanitizeTenantSlug(tenantSlug) : null;
  let query = supabase
    .from(DOCUMENTS_METADATA_TABLE)
    .select("id", { count: "exact", head: true })
    .or(`doc_type.eq.${folderPath},doc_type.like.${folderPath}/%`);

  if (sanitized) query = query.eq("tenant_slug", sanitized);
  else query = query.is("tenant_slug", null);

  const { count, error } = await query;
  if (error) {
    console.error("[countDocumentsInFolderPath] failed", { tenantSlug: sanitized, folderPath, error: error.message });
    throw new Error(error.message);
  }

  return Number(count ?? 0);
}

export async function deleteDocumentFolderById(id: number): Promise<boolean> {
  const { error } = await supabase
    .from(DOCUMENT_FOLDERS_TABLE)
    .delete()
    .eq("id", Number(id));

  if (error) {
    console.error("[deleteDocumentFolderById] failed", { id, error: error.message });
    throw new Error(error.message);
  }

  return true;
}

export async function insertActivityLog(input: {
  actor_user_id?: number | null;
  actor_name?: string | null;
  actor_email?: string | null;
  actor_role?: string | null;
  actor_type?: string | null;
  action_type: string;
  entity_type: string;
  entity_id?: string | null;
  tenant_slug?: string | null;
  organization_id?: string | null;
  client_id?: string | null;
  file_name?: string | null;
  previous_value?: string | null;
  new_value?: string | null;
  metadata?: Record<string, unknown> | null;
  ip_address?: string | null;
  status?: string;
}): Promise<ActivityLog | null> {
  const payload = {
    actor_user_id: input.actor_user_id ?? null,
    actor_name: input.actor_name ?? null,
    actor_email: input.actor_email ?? null,
    actor_role: input.actor_role ?? null,
    actor_type: input.actor_type ?? null,
    action_type: input.action_type,
    entity_type: input.entity_type,
    entity_id: input.entity_id ?? null,
    tenant_slug: input.tenant_slug ? sanitizeTenantSlug(input.tenant_slug) : null,
    organization_id: input.organization_id ?? null,
    client_id: input.client_id ?? null,
    file_name: input.file_name ?? null,
    previous_value: input.previous_value ?? null,
    new_value: input.new_value ?? null,
    metadata: input.metadata ?? {},
    ip_address: input.ip_address ?? null,
    status: input.status ?? "success",
  };

  const { data, error } = await supabase
    .from("activity_logs")
    .insert(payload)
    .select("*")
    .single();

  if (error) {
    console.error("[insertActivityLog] failed", {
      error: error.message,
      code: (error as any)?.code,
      details: (error as any)?.details,
      action_type: payload.action_type,
      entity_type: payload.entity_type,
      tenant_slug: payload.tenant_slug,
      actor_user_id: payload.actor_user_id,
      status: payload.status,
    });
    return null;
  }

  return data as ActivityLog;
}

export async function listActivityLogs(input?: {
  search?: string;
  actionType?: string;
  tenantSlug?: string;
  tenantSlugs?: string[];
  from?: string;
  to?: string;
  limit?: number;
}): Promise<ActivityLog[]> {
  let query = supabase
    .from("activity_logs")
    .select("*");

  if (input?.search && input.search.trim()) {
    const q = input.search.trim();
    query = query.or(`file_name.ilike.%${q}%,actor_name.ilike.%${q}%,actor_email.ilike.%${q}%`);
  }

  if (input?.actionType && input.actionType !== "all") {
    query = query.eq("action_type", input.actionType);
  }

  const normalizedTenantSlugs = (input?.tenantSlugs ?? [])
    .map((slug) => sanitizeTenantSlug(slug))
    .filter(Boolean);

  if (normalizedTenantSlugs.length > 0) {
    query = query.in("tenant_slug", normalizedTenantSlugs);
  } else if (input?.tenantSlug && input.tenantSlug !== "all") {
    query = query.eq("tenant_slug", sanitizeTenantSlug(input.tenantSlug));
  }

  if (input?.from) query = query.gte("created_at", input.from);
  if (input?.to) query = query.lte("created_at", input.to);

  const { data, error } = await query
    .order("created_at", { ascending: false })
    .limit(Math.min(Math.max(input?.limit ?? 200, 1), 1000));
  if (error) {
    console.error("[listActivityLogs] failed", error.message);
    return [];
  }

  return (data || []) as ActivityLog[];
}

export async function backfillDocumentsOrganizationIds(): Promise<{
  found: number;
  updated: number;
  unmatchedTenantSlugs: string[];
}> {
  const { data: rows, error: rowsError } = await supabase
    .from(DOCUMENTS_METADATA_TABLE)
    .select("id, tenant_slug")
    .is("organization_id", null);

  if (rowsError) throw new Error(`backfillDocumentsOrganizationIds: ${rowsError.message}`);

  const pendingRows = (rows || []) as Array<{ id: string; tenant_slug: string | null }>;
  const found = pendingRows.length;

  if (found === 0) {
    console.info("[documents_metadata.backfill_org] no rows with null organization_id");
    return { found: 0, updated: 0, unmatchedTenantSlugs: [] };
  }

  const { data: tenants, error: tenantError } = await supabase
    .from("portal_tenants")
    .select("id, slug");

  if (tenantError) throw new Error(`backfillDocumentsOrganizationIds tenants lookup failed: ${tenantError.message}`);

  const tenantMap = new Map<string, string>();
  for (const t of (tenants || []) as Array<{ id: number | string; slug: string }>) {
    tenantMap.set(sanitizeTenantSlug(t.slug), String(t.id));
  }

  const idsByOrg = new Map<string, string[]>();
  const unmatched = new Set<string>();

  for (const row of pendingRows) {
    const rowSlug = sanitizeTenantSlug(row.tenant_slug);
    const orgId = tenantMap.get(rowSlug);

    if (!orgId) {
      unmatched.add(rowSlug || "(empty)");
      continue;
    }

    const list = idsByOrg.get(orgId) || [];
    list.push(String(row.id));
    idsByOrg.set(orgId, list);
  }

  let updated = 0;
  const groupedUpdates = Array.from(idsByOrg.entries());
  for (const [orgId, ids] of groupedUpdates) {
    const { data: updatedRows, error: updateError } = await supabase
      .from(DOCUMENTS_METADATA_TABLE)
      .update({ organization_id: orgId, updated_at: new Date().toISOString() })
      .in("id", ids)
      .is("organization_id", null)
      .select("id");

    if (updateError) {
      throw new Error(`backfillDocumentsOrganizationIds update failed for org ${orgId}: ${updateError.message}`);
    }

    updated += (updatedRows || []).length;
  }

  console.info("[documents_metadata.backfill_org] complete", {
    found,
    updated,
    unmatchedTenantSlugs: Array.from(unmatched),
  });

  if (unmatched.size > 0) {
    console.warn("[documents_metadata.backfill_org] unmatched tenant slugs", {
      unmatchedTenantSlugs: Array.from(unmatched),
    });
  }

  return {
    found,
    updated,
    unmatchedTenantSlugs: Array.from(unmatched),
  };
}

export async function migrateLegacyDocumentsToGlobal(slug: string): Promise<{ migrated: number; skipped: number }> {
  const tenantSlug = sanitizeTenantSlug(slug);
  const legacyTables = [`${tenantSlug}_documents_list`, `${tenantSlug}_documents`];

  let migrated = 0;
  let skipped = 0;

  for (const table of legacyTables) {
    const { data, error } = await supabase.from(table).select("*");
    if (error || !data || data.length === 0) continue;

    for (const row of data as Record<string, unknown>[]) {
      const insertPayload = {
        tenant_slug: tenantSlug,
        organization_id: null,
        client_id: null,
        name: (row.name as string) ?? "Untitled",
        description: (row.description as string | null) ?? null,
        doc_type: (row.doc_type as string | null) ?? null,
        file_key: (row.file_key as string) ?? "",
        file_url: (row.file_url as string | null) ?? null,
        file_name: (row.file_name as string | null) ?? null,
        file_size: (row.file_size as number | null) ?? null,
        mime_type: (row.mime_type as string | null) ?? null,
        year: (row.year as number | null) ?? null,
        month: (row.month as number | null) ?? null,
        uploaded_by_name: (row.uploaded_by_name as string | null) ?? null,
        uploaded_by_user_id: null,
        updated_at: new Date().toISOString(),
      };

      const { error: insertError } = await supabase
        .from(DOCUMENTS_METADATA_TABLE)
        .insert(insertPayload);

      if (insertError) {
        skipped += 1;
      } else {
        migrated += 1;
      }
    }
  }

  return { migrated, skipped };
}

// ─── Coaching ─────────────────────────────────────────────────────────────────

export async function getCoachingItems(slug: string, year?: number, quarter?: number): Promise<CoachingItem[]> {
  let query = supabase
    .from(`${slug}_coaching`)
    .select("*")
    .order("sort_order");
  if (year !== undefined) query = query.eq("year", year);
  if (quarter !== undefined) query = query.eq("quarter", quarter);
  const { data, error } = await query;
  if (error) return [];
  return (data || []) as CoachingItem[];
}

export async function insertCoachingItem(slug: string, item: Omit<CoachingItem, "id" | "created_at" | "updated_at">): Promise<void> {
  const { error } = await supabase.from(`${slug}_coaching`).insert(item);
  if (error) throw new Error(error.message);
}

export async function toggleCoachingItem(slug: string, id: number, completed: boolean): Promise<void> {
  const { error } = await supabase
    .from(`${slug}_coaching`)
    .update({ completed, updated_at: new Date().toISOString() })
    .eq("id", id);
  if (error) throw new Error(error.message);
}

export async function deleteCoachingItem(slug: string, id: number): Promise<void> {
  const { error } = await supabase.from(`${slug}_coaching`).delete().eq("id", id);
  if (error) throw new Error(error.message);
}

// ─── KPI Metrics ──────────────────────────────────────────────────────────────

export async function getKpiMetrics(slug: string, year: number): Promise<KpiMetric[]> {
  const { data, error } = await supabase
    .from(`${slug}_kpi_metrics`)
    .select("*")
    .eq("year", year)
    .order("month");
  if (error) return [];
  return (data || []).map((r: Record<string, unknown>) => ({
    ...r,
    cac: parseFloat(r.cac as string),
    churn_rate: parseFloat(r.churn_rate as string),
    ltv: parseFloat(r.ltv as string),
  })) as KpiMetric[];
}

export async function upsertKpiMetric(slug: string, data: Omit<KpiMetric, "id">): Promise<void> {
  const { error } = await supabase
    .from(`${slug}_kpi_metrics`)
    .upsert(data, { onConflict: "year,month" });
  if (error) throw new Error(error.message);
}

// ─── Time Logs ────────────────────────────────────────────────────────────────

export async function getTimeLogs(slug: string, year: number, month: number): Promise<TimeLog[]> {
  const { data, error } = await supabase
    .from(`${slug}_time_logs`)
    .select("*")
    .eq("year", year)
    .eq("month", month)
    .order("hours", { ascending: false });
  if (error) return [];
  return (data || []).map((r: Record<string, unknown>) => ({ ...r, hours: parseFloat(r.hours as string) })) as TimeLog[];
}

export async function insertTimeLog(slug: string, log: Omit<TimeLog, "id" | "created_at">): Promise<void> {
  const { error } = await supabase.from(`${slug}_time_logs`).insert(log);
  if (error) throw new Error(error.message);
}

// ─── Sales Tracker ────────────────────────────────────────────────────────────

export async function getSalesTracker(slug: string, year: number, month: number): Promise<SalesTracker | null> {
  const { data, error } = await supabase
    .from(`${slug}_sales_tracker`)
    .select("*")
    .eq("year", year)
    .eq("month", month)
    .single();
  if (error || !data) return null;
  return data as SalesTracker;
}

export async function getSalesTrackerByYear(slug: string, year: number): Promise<SalesTracker[]> {
  const { data, error } = await supabase
    .from(`${slug}_sales_tracker`)
    .select("*")
    .eq("year", year)
    .order("month");
  if (error) return [];
  return (data || []) as SalesTracker[];
}

export async function upsertSalesTracker(slug: string, data: Omit<SalesTracker, "id">): Promise<void> {
  const { error } = await supabase
    .from(`${slug}_sales_tracker`)
    .upsert(data, { onConflict: "year,month" });
  if (error) throw new Error(error.message);
}

// ─── Chat ─────────────────────────────────────────────────────────────────────

const GLOBAL_CHAT_TABLE = "portal_chat_messages";
const CHAT_READS_TABLE = "portal_chat_reads";

type PortalChatMessageRow = {
  id: number;
  tenant_slug: string;
  assignment_id: number | null;
  dm_key: string | null;
  organization_id: string | null;
  sender_user_id: string | null;
  sender_name: string | null;
  sender_role: string | null;
  message_text: string | null;
  message_type: string;
  file_url: string | null;
  file_key: string | null;
  file_name: string | null;
  file_size: number | null;
  mime_type: string | null;
  document_metadata_id: string | null;
  thread_id: number | null;
  parent_message_id: number | null;
  reply_count: number | null;
  reply_to_message_id: number | null;
  reply_to_sender_name: string | null;
  reply_to_message_preview: string | null;
  created_at: string;
  updated_at: string;
};

export type DmConversationSummary = {
  dmKey: string;
  tenantSlug: string;
  tenantName: string | null;
  peerUserId: number;
  peerDisplayName: string;
  peerRole: string | null;
  lastMessage: string | null;
  lastMessageAt: string;
  unreadCount: number;
};

function parseDmParticipants(dmKey: string): { a: number; b: number } | null {
  const m = /^dm:u(\d+):u(\d+)$/.exec(dmKey || "");
  if (!m) return null;
  const a = Number(m[1]);
  const b = Number(m[2]);
  if (!Number.isFinite(a) || !Number.isFinite(b)) return null;
  return { a, b };
}

function mapGlobalChatRowToChatMessage(row: PortalChatMessageRow): ChatMessage {
  const senderUserId = row.sender_user_id != null ? Number(row.sender_user_id) : null;
  return {
    id: Number(row.id),
    sender_user_id: Number.isFinite(senderUserId) ? senderUserId : null,
    sender_role: row.sender_role === "admin" ? "admin" : "client",
    sender_name: row.sender_name ?? "Unknown",
    sender: row.sender_name ?? "Unknown",
    role: row.sender_role ?? "client",
    message: row.message_text,
    read: false,
    file_key: row.file_key,
    file_url: row.file_url,
    file_name: row.file_name,
    file_size: row.file_size,
    mime_type: row.mime_type,
    archive_year: null,
    archive_month: null,
    portal_document_id: null,
    reply_to_message_id: row.reply_to_message_id ?? null,
    reply_to_sender_name: row.reply_to_sender_name ?? null,
    reply_to_message_preview: row.reply_to_message_preview ?? null,
    thread_id: row.thread_id ?? row.parent_message_id ?? null,
    reply_count: row.reply_count ?? 0,
    created_at: row.created_at,
  };
}

export async function getGlobalChatMessages(
  slug: string,
  limit = 200,
  beforeId?: number,
  search?: string,
  assignmentId?: number | null,
  assignmentNullOnly = false,
  dmKey?: string | null,
  visibilityScope: "workspace_public" | "staff_only" = "workspace_public",
): Promise<ChatMessage[]> {
  const tenantSlug = sanitizeTenantSlug(slug);

  let query = supabase
    .from(GLOBAL_CHAT_TABLE)
    .select("*");

  if (dmKey) {
    query = query.eq("dm_key", dmKey);
  } else {
    query = query.eq("tenant_slug", tenantSlug).is("dm_key", null);
  }

  query = query
    .in("message_type", ["text", "file", "attachment"])
    .eq("visibility_scope", visibilityScope)
    .is("thread_id", null)
    .order("id", { ascending: false })
    .limit(limit);

  if (!dmKey) {
    if (!dmKey) {
      if (assignmentId != null) {
        query = query.eq("assignment_id", assignmentId);
      } else if (assignmentNullOnly) {
        query = query.is("assignment_id", null);
      }
    }
  }

  if (beforeId !== undefined) {
    query = query.lt("id", beforeId);
  }

  if (search && search.trim()) {
    const q = search.trim().replace(/,/g, " ");
    query = query.or(`message_text.ilike.%${q}%,file_name.ilike.%${q}%`);
  }

  const { data, error } = await query;
  if (error) {
    console.error("[getGlobalChatMessages] query failed", {
      tenantSlug,
      limit,
      beforeId,
      search,
      error: error.message,
      code: (error as any)?.code,
      details: (error as any)?.details,
      hint: (error as any)?.hint,
    });
    throw new Error(error.message);
  }

  const rows = (data || []) as PortalChatMessageRow[];
  return rows.reverse().map(mapGlobalChatRowToChatMessage);
}

async function insertGlobalChatMessage(payload: Record<string, unknown>, label: string): Promise<ChatMessage> {
  const { data, error } = await supabase
    .from(GLOBAL_CHAT_TABLE)
    .insert(payload)
    .select("*")
    .single();

  if (error || !data) {
    console.error(`[${label}] insert failed`, {
      payload,
      error: error?.message,
      code: (error as any)?.code,
      details: (error as any)?.details,
      hint: (error as any)?.hint,
    });
    throw new Error(error?.message || `Failed to insert ${label}`);
  }

  return mapGlobalChatRowToChatMessage(data as PortalChatMessageRow);
}

export async function insertGlobalChatTextMessage(input: {
  tenant_slug: string;
  assignment_id?: number | null;
  dm_key?: string | null;
  organization_id: string | null;
  sender_user_id: string | null;
  sender_name: string | null;
  sender_role: string | null;
  message_text: string;
  visibility_scope?: "workspace_public" | "staff_only";
  thread_id?: number | null;
  parent_message_id?: number | null;
  reply_count?: number | null;
  reply_to_message_id?: number | null;
  reply_to_sender_name?: string | null;
  reply_to_message_preview?: string | null;
}): Promise<ChatMessage> {
  const payload = {
    tenant_slug: sanitizeTenantSlug(input.tenant_slug),
    assignment_id: input.assignment_id ?? null,
    dm_key: input.dm_key ?? null,
    organization_id: input.organization_id,
    sender_user_id: input.sender_user_id,
    sender_name: input.sender_name,
    sender_role: input.sender_role,
    message_text: input.message_text,
    visibility_scope: input.visibility_scope ?? "workspace_public",
    message_type: "text",
    thread_id: input.thread_id ?? input.parent_message_id ?? null,
    parent_message_id: input.parent_message_id ?? input.thread_id ?? null,
    reply_count: input.reply_count ?? 0,
    file_url: null,
    file_key: null,
    file_name: null,
    file_size: null,
    mime_type: null,
    document_metadata_id: null,
    reply_to_message_id: input.reply_to_message_id ?? null,
    reply_to_sender_name: input.reply_to_sender_name ?? null,
    reply_to_message_preview: input.reply_to_message_preview ?? null,
  };

  return insertGlobalChatMessage(payload, "insertGlobalChatTextMessage");
}

export async function insertGlobalChatFileMessage(input: {
  tenant_slug: string;
  assignment_id?: number | null;
  dm_key?: string | null;
  organization_id: string | null;
  sender_user_id: string | null;
  sender_name: string | null;
  sender_role: string | null;
  message_text: string | null;
  visibility_scope?: "workspace_public" | "staff_only";
  file_url: string;
  file_key: string;
  file_name: string;
  file_size: number;
  mime_type: string;
  document_metadata_id: string | null;
  message_type?: "file" | "attachment";
  thread_id?: number | null;
  parent_message_id?: number | null;
  reply_count?: number | null;
  reply_to_message_id?: number | null;
  reply_to_sender_name?: string | null;
  reply_to_message_preview?: string | null;
}): Promise<ChatMessage> {
  const payload = {
    tenant_slug: sanitizeTenantSlug(input.tenant_slug),
    assignment_id: input.assignment_id ?? null,
    dm_key: input.dm_key ?? null,
    organization_id: input.organization_id,
    sender_user_id: input.sender_user_id,
    sender_name: input.sender_name,
    sender_role: input.sender_role,
    message_text: input.message_text,
    visibility_scope: input.visibility_scope ?? "workspace_public",
    message_type: input.message_type ?? "file",
    thread_id: input.thread_id ?? input.parent_message_id ?? null,
    parent_message_id: input.parent_message_id ?? input.thread_id ?? null,
    reply_count: input.reply_count ?? 0,
    file_url: input.file_url,
    file_key: input.file_key,
    file_name: input.file_name,
    file_size: input.file_size,
    mime_type: input.mime_type,
    document_metadata_id: input.document_metadata_id,
    reply_to_message_id: input.reply_to_message_id ?? null,
    reply_to_sender_name: input.reply_to_sender_name ?? null,
    reply_to_message_preview: input.reply_to_message_preview ?? null,
  };

  return insertGlobalChatMessage(payload, "insertGlobalChatFileMessage");
}

export async function getChatMessages(
  slug: string,
  limit = 200,
  beforeId?: number,
  search?: string,
  assignmentId?: number | null,
  assignmentNullOnly = false,
  dmKey?: string | null,
  visibilityScope: "workspace_public" | "staff_only" = "workspace_public",
): Promise<ChatMessage[]> {
  const tenantSlug = sanitizeTenantSlug(slug);

  try {
    const globalMessages = await getGlobalChatMessages(tenantSlug, limit, beforeId, search, assignmentId, assignmentNullOnly, dmKey, visibilityScope);
    if (globalMessages.length > 0) return globalMessages;
  } catch (error) {
    console.error("[getChatMessages] global chat query failed; attempting legacy fallback", {
      tenantSlug,
      error: error instanceof Error ? error.message : String(error),
    });
  }

  // Legacy fallback is only for unscoped chat reads. Assignment-scoped conversations are global-only.
  if (dmKey || assignmentId != null || assignmentNullOnly) return [];

  // Legacy fallback: only fetch top-level messages (thread_id IS NULL) from tenant-specific table
  let query = supabase
    .from(`${tenantSlug}_chat`)
    .select("*")
    .is("thread_id", null)
    .order("created_at", { ascending: false })
    .limit(limit);

  if (!dmKey) {
    if (!dmKey) {
      if (assignmentId != null) {
        query = query.eq("assignment_id", assignmentId);
      } else if (assignmentNullOnly) {
        query = query.is("assignment_id", null);
      }
    }
  }

  if (beforeId !== undefined) {
    query = query.lt("id", beforeId);
  }

  if (search && search.trim()) {
    query = query.ilike("message", `%${search.trim()}%`);
  }

  const { data, error } = await query;
  if (error) {
    const code = (error as any)?.code;
    if (code !== "42P01") {
      console.error("[getChatMessages] legacy fallback query failed", {
        tenantSlug,
        error: error.message,
        code,
        details: (error as any)?.details,
        hint: (error as any)?.hint,
      });
    }
    return [];
  }

  // Return oldest-first for display
  return ((data || []) as ChatMessage[]).reverse();
}

export async function getChatReadState(input: {
  userId: number;
  tenantSlug: string;
  assignmentId?: number | null;
  dmKey?: string | null;
}): Promise<{ lastReadMessageId: number | null; lastReadAt: string | null } | null> {
  const safeSlug = sanitizeTenantSlug(input.tenantSlug);

  let query = supabase
    .from(CHAT_READS_TABLE)
    .select("last_read_message_id,last_read_at")
    .eq("user_id", Number(input.userId));

  if (input.dmKey) {
    // DM read state is keyed by user + dm_key (tenant-agnostic).
    // If multiple tenant-scoped legacy rows exist, use the most recent cursor.
    query = query
      .eq("dm_key", input.dmKey)
      .is("assignment_id", null)
      .order("last_read_at", { ascending: false, nullsFirst: false })
      .order("last_read_message_id", { ascending: false, nullsFirst: false })
      .order("updated_at", { ascending: false, nullsFirst: false })
      .limit(1);
  } else if (input.assignmentId != null) {
    query = query
      .eq("tenant_slug", safeSlug)
      .eq("assignment_id", Number(input.assignmentId))
      .is("dm_key", null)
      .limit(1);
  } else {
    query = query
      .eq("tenant_slug", safeSlug)
      .is("assignment_id", null)
      .is("dm_key", null)
      .limit(1);
  }

  const { data, error } = await query.maybeSingle();
  if (error) {
    console.error("[getChatReadState] failed", error.message);
    return null;
  }
  if (!data) return null;

  return {
    lastReadMessageId: data.last_read_message_id == null ? null : Number(data.last_read_message_id),
    lastReadAt: data.last_read_at == null ? null : String(data.last_read_at),
  };
}

export async function upsertChatReadState(input: {
  userId: number;
  tenantSlug: string;
  assignmentId?: number | null;
  dmKey?: string | null;
  lastReadMessageId?: number | null;
  lastReadAt?: string | null;
}): Promise<void> {
  const safeSlug = sanitizeTenantSlug(input.tenantSlug);
  const laneAssignmentId = input.dmKey ? null : (input.assignmentId != null ? Number(input.assignmentId) : null);
  const laneDmKey = input.dmKey ?? null;

  const payload: Record<string, unknown> = {
    user_id: Number(input.userId),
    tenant_slug: safeSlug,
    assignment_id: laneAssignmentId,
    dm_key: laneDmKey,
    last_read_message_id: input.lastReadMessageId ?? null,
    last_read_at: input.lastReadAt ?? null,
    updated_at: new Date().toISOString(),
  };

  const debugContext = {
    supabaseUrl: SUPABASE_URL_SAFE,
    table: CHAT_READS_TABLE,
    scope: {
      user_id: Number(input.userId),
      tenant_slug: safeSlug,
      assignment_id: laneAssignmentId,
      dm_key: laneDmKey,
    },
    payload,
  };

  let findQuery = supabase
    .from(CHAT_READS_TABLE)
    .select("id")
    .eq("user_id", Number(input.userId))
    .eq("tenant_slug", safeSlug)
    .limit(1);

  if (laneDmKey) {
    findQuery = findQuery.eq("dm_key", laneDmKey).is("assignment_id", null);
  } else if (laneAssignmentId != null) {
    findQuery = findQuery.eq("assignment_id", laneAssignmentId).is("dm_key", null);
  } else {
    findQuery = findQuery.is("assignment_id", null).is("dm_key", null);
  }

  const { data: existing, error: findErr } = await findQuery.maybeSingle();
  if (findErr) {
    console.error("[upsertChatReadState] find failed", {
      ...debugContext,
      stage: "find",
      error: findErr.message,
      code: (findErr as any)?.code,
      details: (findErr as any)?.details,
      hint: (findErr as any)?.hint,
    });
    throw new Error(findErr.message);
  }

  if (existing?.id) {
    console.log("[upsertChatReadState] update start", { ...debugContext, stage: "update", targetId: Number((existing as any).id) });
    try {
      const { error } = await supabase
        .from(CHAT_READS_TABLE)
        .update(payload)
        .eq("id", Number((existing as any).id));
      if (error) {
        console.error("[upsertChatReadState] update failed", {
          ...debugContext,
          stage: "update",
          targetId: Number((existing as any).id),
          error: error.message,
          code: (error as any)?.code,
          details: (error as any)?.details,
          hint: (error as any)?.hint,
        });
        throw new Error(error.message);
      }
      console.log("[upsertChatReadState] update success", { ...debugContext, stage: "update", targetId: Number((existing as any).id) });
      return;
    } catch (err) {
      const stack = errorWithStack(err);
      console.error("[upsertChatReadState] update exception", {
        ...debugContext,
        stage: "update",
        targetId: Number((existing as any).id),
        error: stack.message,
        stack: stack.stack,
      });
      throw err instanceof Error ? err : new Error(stack.message);
    }
  }

  console.log("[upsertChatReadState] insert start", { ...debugContext, stage: "insert" });
  let insertResultError: any = null;
  try {
    const { error } = await supabase
      .from(CHAT_READS_TABLE)
      .insert(payload);
    insertResultError = error;
  } catch (err) {
    const stack = errorWithStack(err);
    console.error("[upsertChatReadState] insert exception", {
      ...debugContext,
      stage: "insert",
      error: stack.message,
      stack: stack.stack,
    });
    throw err instanceof Error ? err : new Error(stack.message);
  }

  if (!insertResultError) {
    console.log("[upsertChatReadState] insert success", { ...debugContext, stage: "insert" });
    return;
  }

  const code = (insertResultError as any)?.code;
  // Race-safe fallback: another request inserted the same lane cursor first.
  if (code === "23505") {
    let retryUpdate = supabase
      .from(CHAT_READS_TABLE)
      .update(payload)
      .eq("user_id", Number(input.userId))
      .eq("tenant_slug", safeSlug);

    if (laneDmKey) {
      retryUpdate = retryUpdate.eq("dm_key", laneDmKey).is("assignment_id", null);
    } else if (laneAssignmentId != null) {
      retryUpdate = retryUpdate.eq("assignment_id", laneAssignmentId).is("dm_key", null);
    } else {
      retryUpdate = retryUpdate.is("assignment_id", null).is("dm_key", null);
    }

    console.log("[upsertChatReadState] duplicate fallback update start", { ...debugContext, stage: "duplicate_fallback_update" });
    try {
      const { error: retryErr } = await retryUpdate;
      if (!retryErr) {
        console.log("[upsertChatReadState] duplicate fallback update success", { ...debugContext, stage: "duplicate_fallback_update" });
        return;
      }

      console.error("[upsertChatReadState] duplicate fallback update failed", {
        ...debugContext,
        stage: "duplicate_fallback_update",
        error: retryErr.message,
        code: (retryErr as any)?.code,
        details: (retryErr as any)?.details,
        hint: (retryErr as any)?.hint,
      });
      throw new Error(retryErr.message);
    } catch (err) {
      const stack = errorWithStack(err);
      console.error("[upsertChatReadState] duplicate fallback update exception", {
        ...debugContext,
        stage: "duplicate_fallback_update",
        error: stack.message,
        stack: stack.stack,
      });
      throw err instanceof Error ? err : new Error(stack.message);
    }
  }

  console.error("[upsertChatReadState] insert failed", {
    ...debugContext,
    stage: "insert",
    error: insertResultError.message,
    code,
    details: (insertResultError as any)?.details,
    hint: (insertResultError as any)?.hint,
  });
  throw new Error(insertResultError.message);
}

export async function getChatUnreadCount(input: {
  userId: number;
  tenantSlug: string;
  assignmentId?: number | null;
  assignmentNullOnly?: boolean;
  dmKey?: string | null;
  visibilityScope?: "workspace_public" | "staff_only";
}): Promise<number> {
  const safeSlug = sanitizeTenantSlug(input.tenantSlug);
  const state = await getChatReadState({
    userId: input.userId,
    tenantSlug: safeSlug,
    assignmentId: input.assignmentId,
    dmKey: input.dmKey,
  });

  const visibilityScope = input.visibilityScope ?? "workspace_public";

  let query = supabase
    .from(GLOBAL_CHAT_TABLE)
    .select("id", { count: "exact", head: true })
    .eq("visibility_scope", visibilityScope);

  if (input.dmKey) {
    // DM unread is keyed by dm_key (tenant-agnostic).
    query = query.eq("dm_key", input.dmKey);
  } else {
    query = query.eq("tenant_slug", safeSlug).is("dm_key", null);
    if (input.assignmentId != null) {
      query = query.eq("assignment_id", Number(input.assignmentId));
    } else if (input.assignmentNullOnly) {
      query = query.is("assignment_id", null);
    }
  }

  query = query.neq("sender_user_id", Number(input.userId));

  if (state?.lastReadAt) {
    query = query.gt("created_at", state.lastReadAt);
  }

  const { count, error } = await query;
  if (error) {
    console.error("[getChatUnreadCount] failed", error.message);
    return 0;
  }
  return Number(count ?? 0);
}

export async function listDmConversationsForUser(input: {
  userId: number;
  tenantSlug?: string;
}): Promise<DmConversationSummary[]> {
  const currentUserId = Number(input.userId);
  if (!Number.isFinite(currentUserId) || currentUserId <= 0) return [];

  let query = supabase
    .from(GLOBAL_CHAT_TABLE)
    .select("id,dm_key,tenant_slug,message_text,file_name,created_at,sender_user_id")
    .not("dm_key", "is", null)
    .eq("visibility_scope", "workspace_public")
    .order("id", { ascending: false })
    .limit(4000);

  if (input.tenantSlug) {
    query = query.eq("tenant_slug", sanitizeTenantSlug(input.tenantSlug));
  }

  const { data, error } = await query;
  if (error) {
    throw new Error(`listDmConversationsForUser.messages: ${error.message}`);
  }

  const rows = (data || []) as Array<{
    id: number;
    dm_key: string | null;
    tenant_slug: string | null;
    message_text: string | null;
    file_name: string | null;
    created_at: string | null;
    sender_user_id: string | null;
  }>;

  const latestByDm = new Map<string, {
    dmKey: string;
    tenantSlug: string;
    lastMessage: string | null;
    lastMessageAt: string;
  }>();

  for (const row of rows) {
    const dmKey = String(row.dm_key || "");
    if (!dmKey) continue;
    const parsed = parseDmParticipants(dmKey);
    if (!parsed) continue;
    if (parsed.a !== currentUserId && parsed.b !== currentUserId) continue;

    const tenantSlug = sanitizeTenantSlug(row.tenant_slug || "");
    if (!tenantSlug) continue;

    const lastMessage = (row.message_text && row.message_text.trim())
      ? row.message_text
      : (row.file_name ? `📎 ${row.file_name}` : null);
    const lastMessageAt = String(row.created_at || new Date(0).toISOString());

    if (!latestByDm.has(dmKey)) {
      latestByDm.set(dmKey, {
        dmKey,
        tenantSlug,
        lastMessage,
        lastMessageAt,
      });
    }
  }

  const entries = Array.from(latestByDm.values());
  if (!entries.length) return [];

  const peerIds = Array.from(new Set(entries.map((e) => {
    const parsed = parseDmParticipants(e.dmKey)!;
    return parsed.a === currentUserId ? parsed.b : parsed.a;
  })));

  const tenantSlugs = Array.from(new Set(entries.map((e) => e.tenantSlug).filter(Boolean)));

  const [peersResult, tenantsResult] = await Promise.all([
    peerIds.length
      ? supabase.from("portal_users").select("id,name,email,role").in("id", peerIds)
      : Promise.resolve({ data: [], error: null } as any),
    tenantSlugs.length
      ? supabase.from("portal_tenants").select("slug,company_name").in("slug", tenantSlugs)
      : Promise.resolve({ data: [], error: null } as any),
  ]);

  if (peersResult.error) {
    throw new Error(`listDmConversationsForUser.peers: ${peersResult.error.message}`);
  }
  if (tenantsResult.error) {
    throw new Error(`listDmConversationsForUser.tenants: ${tenantsResult.error.message}`);
  }

  const peerById = new Map<number, { id: number; name: string | null; email: string | null; role: string | null }>(
    ((peersResult.data || []) as Array<{ id: number; name: string | null; email: string | null; role: string | null }>)
      .map((p) => [Number(p.id), p]),
  );

  const tenantNameBySlug = new Map<string, string | null>(
    ((tenantsResult.data || []) as Array<{ slug: string; company_name: string | null }>)
      .map((t) => [sanitizeTenantSlug(t.slug), t.company_name ?? null]),
  );

  const unreadByDm = new Map<string, number>();
  await Promise.all(entries.map(async (entry) => {
    const count = await getChatUnreadCount({
      userId: currentUserId,
      tenantSlug: entry.tenantSlug,
      dmKey: entry.dmKey,
      visibilityScope: "workspace_public",
    }).catch(() => 0);
    unreadByDm.set(entry.dmKey, Number(count || 0));
  }));

  const out: DmConversationSummary[] = entries.map((entry) => {
    const parsed = parseDmParticipants(entry.dmKey)!;
    const peerUserId = parsed.a === currentUserId ? parsed.b : parsed.a;
    const peer = peerById.get(peerUserId);

    return {
      dmKey: entry.dmKey,
      tenantSlug: entry.tenantSlug,
      tenantName: tenantNameBySlug.get(entry.tenantSlug) ?? null,
      peerUserId,
      peerDisplayName: (peer?.name || peer?.email || `User ${peerUserId}`).trim(),
      peerRole: peer?.role ?? null,
      lastMessage: entry.lastMessage,
      lastMessageAt: entry.lastMessageAt,
      unreadCount: Number(unreadByDm.get(entry.dmKey) ?? 0),
    };
  });

  out.sort((a, b) => new Date(b.lastMessageAt).getTime() - new Date(a.lastMessageAt).getTime());
  return out;
}

export async function getThreadReplies(
  slug: string,
  parentId: number,
  assignmentId?: number | null,
  assignmentNullOnly = false,
  dmKey?: string | null,
  visibilityScope: "workspace_public" | "staff_only" = "workspace_public",
): Promise<ChatMessage[]> {
  const tenantSlug = sanitizeTenantSlug(slug);

  try {
    let query = supabase
      .from(GLOBAL_CHAT_TABLE)
      .select("*")
      .or(`thread_id.eq.${parentId},parent_message_id.eq.${parentId}`)
      .eq("visibility_scope", visibilityScope);

    if (dmKey) {
      query = query.eq("dm_key", dmKey);
    } else {
      query = query.eq("tenant_slug", tenantSlug);
    }

    query = query.order("created_at", { ascending: true });

    if (!dmKey) {
      if (assignmentId != null) {
        query = query.eq("assignment_id", assignmentId);
      } else if (assignmentNullOnly) {
        query = query.is("assignment_id", null);
      }
    }

    const { data, error } = await query;

    if (!error && data) {
      const rows = (data || []) as PortalChatMessageRow[];
      if (rows.length > 0) return rows.map(mapGlobalChatRowToChatMessage);
    }

    if (error) {
      console.warn("[getThreadReplies] global query failed; falling back to legacy", {
        tenantSlug,
        parentId,
        error: error.message,
        code: (error as any)?.code,
      });
    }
  } catch (err) {
    console.warn("[getThreadReplies] global query threw; falling back to legacy", {
      tenantSlug,
      parentId,
      error: err instanceof Error ? err.message : String(err),
    });
  }

  if (dmKey || assignmentId != null || assignmentNullOnly) return [];

  const { data, error } = await supabase
    .from(`${tenantSlug}_chat`)
    .select("*")
    .eq("thread_id", parentId)
    .order("created_at", { ascending: true });
  if (error) {
    const code = (error as any)?.code;
    if (code !== "42P01") {
      console.warn("[getThreadReplies] legacy fallback query failed", {
        tenantSlug,
        parentId,
        error: error.message,
        code,
      });
    }
    return [];
  }
  return (data || []) as ChatMessage[];
}

export async function incrementReplyCount(
  slug: string,
  parentId: number,
  assignmentId?: number | null,
  assignmentNullOnly = false,
  dmKey?: string | null,
): Promise<void> {
  const tenantSlug = sanitizeTenantSlug(slug);

  try {
    let readQuery = supabase
      .from(GLOBAL_CHAT_TABLE)
      .select("reply_count")
      .eq("id", parentId);

    if (dmKey) {
      readQuery = readQuery.eq("dm_key", dmKey);
    } else {
      readQuery = readQuery.eq("tenant_slug", tenantSlug);
    }

    if (!dmKey) {
      if (assignmentId != null) {
        readQuery = readQuery.eq("assignment_id", assignmentId);
      } else if (assignmentNullOnly) {
        readQuery = readQuery.is("assignment_id", null);
      }
    }

    const { data: globalRow, error: globalReadErr } = await readQuery.maybeSingle();

    if (!globalReadErr && globalRow) {
      const current = Number((globalRow as any)?.reply_count ?? 0);
      let updateQuery = supabase
        .from(GLOBAL_CHAT_TABLE)
        .update({ reply_count: Math.max(0, current + 1) })
        .eq("id", parentId);

      if (dmKey) {
        updateQuery = updateQuery.eq("dm_key", dmKey);
      } else {
        updateQuery = updateQuery.eq("tenant_slug", tenantSlug);
      }

      if (!dmKey) {
        if (assignmentId != null) {
        updateQuery = updateQuery.eq("assignment_id", assignmentId);
      } else if (assignmentNullOnly) {
        updateQuery = updateQuery.is("assignment_id", null);
      }
      }

      const { error: globalUpdateErr } = await updateQuery;
      if (!globalUpdateErr) return;
    }
  } catch {
    // fall through to legacy
  }

  // Legacy fallback for unscoped reads only
  if (dmKey || assignmentId != null || assignmentNullOnly) return;

  const { data: row } = await supabase
    .from(`${tenantSlug}_chat`)
    .select("reply_count")
    .eq("id", parentId)
    .single();

  const current = Number((row as any)?.reply_count ?? 0);

  await supabase
    .from(`${tenantSlug}_chat`)
    .update({ reply_count: Math.max(0, current + 1) })
    .eq("id", parentId);
}

export async function insertChatMessageSupabase(
  slug: string,
  msg: Omit<ChatMessage, "id" | "created_at">
): Promise<ChatMessage> {
  const tableName = `${slug}_chat`;

  const basePayload = {
    sender_user_id: msg.sender_user_id ?? null,
    sender_name: msg.sender_name,
    sender_role: msg.sender_role,
    sender: msg.sender_name,
    role: msg.sender_role,
    message: msg.message ?? null,
    read: msg.read,
    file_key: msg.file_key ?? null,
    file_url: msg.file_url ?? null,
    file_name: msg.file_name ?? null,
    file_size: msg.file_size ?? null,
    mime_type: msg.mime_type ?? null,
    archive_year: msg.archive_year ?? null,
    archive_month: msg.archive_month ?? null,
    portal_document_id: msg.portal_document_id ?? null,
    thread_id: msg.thread_id ?? null,
    reply_count: msg.reply_count ?? 0,
  } as Record<string, unknown>;

  const attemptInsert = async (payload: Record<string, unknown>, label: string) => {
    const { data, error } = await supabase.from(tableName).insert(payload).select().single();
    if (error) {
      const rawError = JSON.stringify(error, null, 2);
      console.error(`[insertChatMessageSupabase] ${label} raw error`, rawError);
      console.error("[insertChatMessageSupabase] insert context", {
        tableName,
        tenantSlug: slug,
        payload,
        file_url: payload.file_url ?? null,
        file_name: payload.file_name ?? null,
        file_key: payload.file_key ?? null,
        portal_document_id: payload.portal_document_id ?? null,
        portal_document_id_type: typeof payload.portal_document_id,
      });

      const formatted = [
        (error as any)?.message,
        (error as any)?.details,
        (error as any)?.hint,
        (error as any)?.code,
      ]
        .filter(Boolean)
        .join(" | ");

      const fallbackString = String((error as any)?.message ?? "").trim();
      throw new Error(formatted || fallbackString || rawError || "Unknown chat insert error");
    }

    return data as ChatMessage;
  };

  try {
    return await attemptInsert(basePayload, "primary insert");
  } catch (primaryErr) {
    const detail = primaryErr instanceof Error ? primaryErr.message : String(primaryErr);

    // Fallback for legacy tenant chat schemas that still use sender/role but do not have sender_name/sender_role/read/etc
    const legacyPayload = {
      sender: msg.sender_name,
      role: msg.sender_role,
      message: msg.message ?? null,
      file_key: msg.file_key ?? null,
      file_url: msg.file_url ?? null,
      file_name: msg.file_name ?? null,
      file_size: msg.file_size ?? null,
      mime_type: msg.mime_type ?? null,
      archive_year: msg.archive_year ?? null,
      archive_month: msg.archive_month ?? null,
      portal_document_id: msg.portal_document_id ?? null,
      thread_id: msg.thread_id ?? null,
      reply_count: msg.reply_count ?? 0,
    } as Record<string, unknown>;

    try {
      console.warn("[insertChatMessageSupabase] primary failed, retrying with legacy payload", {
        tableName,
        tenantSlug: slug,
        detail,
      });
      return await attemptInsert(legacyPayload, "legacy fallback insert");
    } catch (legacyErr) {
      const legacyDetail = legacyErr instanceof Error ? legacyErr.message : String(legacyErr);
      throw new Error(`Primary: ${detail}. Legacy fallback: ${legacyDetail}`);
    }
  }
}

export async function getGlobalChatMessageById(
  slug: string,
  id: number,
  assignmentId?: number | null,
  assignmentNullOnly = false,
  dmKey?: string | null,
): Promise<PortalChatMessageRow | null> {
  const tenantSlug = sanitizeTenantSlug(slug);
  let query = supabase
    .from(GLOBAL_CHAT_TABLE)
    .select("*")
    .eq("id", id);

  if (dmKey) {
    query = query.eq("dm_key", dmKey);
  } else {
    query = query.eq("tenant_slug", tenantSlug).is("dm_key", null);
  }

  if (!dmKey) {
    if (!dmKey) {
      if (assignmentId != null) {
        query = query.eq("assignment_id", assignmentId);
      } else if (assignmentNullOnly) {
        query = query.is("assignment_id", null);
      }
    }
  }

  const { data, error } = await query.maybeSingle();

  if (error) {
    throw new Error(error.message);
  }

  return (data as PortalChatMessageRow | null) ?? null;
}

export async function decrementReplyCount(
  slug: string,
  parentId: number,
  assignmentId?: number | null,
  assignmentNullOnly = false,
  dmKey?: string | null,
): Promise<void> {
  const tenantSlug = sanitizeTenantSlug(slug);

  try {
    let readQuery = supabase
      .from(GLOBAL_CHAT_TABLE)
      .select("reply_count")
      .eq("id", parentId);

    if (dmKey) {
      readQuery = readQuery.eq("dm_key", dmKey);
    } else {
      readQuery = readQuery.eq("tenant_slug", tenantSlug);
    }

    if (!dmKey) {
      if (assignmentId != null) {
        readQuery = readQuery.eq("assignment_id", assignmentId);
      } else if (assignmentNullOnly) {
        readQuery = readQuery.is("assignment_id", null);
      }
    }

    const { data: globalRow, error: globalReadErr } = await readQuery.maybeSingle();

    if (!globalReadErr && globalRow) {
      const current = Math.max(0, Number((globalRow as any)?.reply_count ?? 0));
      const next = Math.max(0, current - 1);

      let updateQuery = supabase
        .from(GLOBAL_CHAT_TABLE)
        .update({ reply_count: next })
        .eq("id", parentId);

      if (dmKey) {
        updateQuery = updateQuery.eq("dm_key", dmKey);
      } else {
        updateQuery = updateQuery.eq("tenant_slug", tenantSlug);
      }

      if (!dmKey) {
        if (assignmentId != null) {
        updateQuery = updateQuery.eq("assignment_id", assignmentId);
      } else if (assignmentNullOnly) {
        updateQuery = updateQuery.is("assignment_id", null);
      }
      }

      const { error: globalUpdateErr } = await updateQuery;
      if (!globalUpdateErr) return;
    }
  } catch {
    // fall through to legacy
  }

  // Legacy fallback for unscoped reads only
  if (dmKey || assignmentId != null || assignmentNullOnly) return;

  const { data: row } = await supabase
    .from(`${tenantSlug}_chat`)
    .select("reply_count")
    .eq("id", parentId)
    .single();

  const current = Math.max(0, Number((row as any)?.reply_count ?? 0));

  await supabase
    .from(`${tenantSlug}_chat`)
    .update({ reply_count: Math.max(0, current - 1) })
    .eq("id", parentId);
}

export async function deleteGlobalChatMessage(
  slug: string,
  id: number,
  assignmentId?: number | null,
  assignmentNullOnly = false,
  dmKey?: string | null,
): Promise<{ deleted: boolean; parentId: number | null; cascadeDeleted: number }> {
  const tenantSlug = sanitizeTenantSlug(slug);

  let targetQuery = supabase
    .from(GLOBAL_CHAT_TABLE)
    .select("id, thread_id, parent_message_id, assignment_id")
    .eq("id", id);

  if (dmKey) {
    targetQuery = targetQuery.eq("dm_key", dmKey);
  } else {
    targetQuery = targetQuery.eq("tenant_slug", tenantSlug);
    if (assignmentId != null) {
      targetQuery = targetQuery.eq("assignment_id", assignmentId);
    } else if (assignmentNullOnly) {
      targetQuery = targetQuery.is("assignment_id", null);
    }
  }

  const { data: target, error: targetErr } = await targetQuery.maybeSingle();
  if (targetErr) throw new Error(targetErr.message);
  if (!target) return { deleted: false, parentId: null, cascadeDeleted: 0 };

  const parentId = (target as any)?.thread_id ?? (target as any)?.parent_message_id ?? null;
  const targetAssignmentId = (target as any)?.assignment_id ?? null;

  // If deleting a parent message, cascade delete global thread replies for that parent.
  let cascadeDeleted = 0;
  if (parentId == null) {
    let childrenQuery = supabase
      .from(GLOBAL_CHAT_TABLE)
      .select("id")
      .or(`thread_id.eq.${id},parent_message_id.eq.${id}`);

    if (dmKey) {
      childrenQuery = childrenQuery.eq("dm_key", dmKey);
    } else {
      childrenQuery = childrenQuery.eq("tenant_slug", tenantSlug).eq("assignment_id", targetAssignmentId);
    }

    const { data: children, error: childrenErr } = await childrenQuery;
    if (childrenErr) throw new Error(childrenErr.message);

    const childIds = (children || []).map((r: any) => r.id).filter((v: any) => Number.isFinite(Number(v)));
    if (childIds.length > 0) {
      let delChildren = supabase.from(GLOBAL_CHAT_TABLE).delete().in("id", childIds);
      if (dmKey) {
        delChildren = delChildren.eq("dm_key", dmKey);
      } else {
        delChildren = delChildren.eq("tenant_slug", tenantSlug).eq("assignment_id", targetAssignmentId);
      }
      const { error: delChildrenErr } = await delChildren;
      if (delChildrenErr) throw new Error(delChildrenErr.message);
      cascadeDeleted = childIds.length;
    }
  }

  let delQuery = supabase.from(GLOBAL_CHAT_TABLE).delete().eq("id", id);
  if (dmKey) {
    delQuery = delQuery.eq("dm_key", dmKey);
  } else {
    delQuery = delQuery.eq("tenant_slug", tenantSlug);
    if (assignmentId != null) {
      delQuery = delQuery.eq("assignment_id", assignmentId);
    } else if (assignmentNullOnly) {
      delQuery = delQuery.is("assignment_id", null);
    }
  }

  const { error: delErr } = await delQuery;
  if (delErr) throw new Error(delErr.message);

  return { deleted: true, parentId, cascadeDeleted };
}

export async function deleteChatMessageSupabase(
  slug: string,
  id: number
): Promise<void> {
  const tenantSlug = sanitizeTenantSlug(slug);
  const { error } = await supabase.from(`${tenantSlug}_chat`).delete().eq("id", id);

  if (error) {
    const code = (error as any)?.code;
    // Missing legacy table should fail gracefully now.
    if (code === "42P01") return;
    throw new Error(error.message);
  }
}

// ─── Client Roster ────────────────────────────────────────────────────────────

export async function getClientRoster(slug: string): Promise<ClientRosterEntry[]> {
  const { data, error } = await supabase
    .from(`${slug}_client_roster`)
    .select("*")
    .order("client_name", { ascending: true });
  if (error) return [];
  return (data || []).map((r: Record<string, unknown>) => ({
    ...r,
    monthly_amount: parseFloat((r.monthly_amount ?? 0) as string),
    ltv: parseFloat((r.ltv ?? 0) as string),
    total_income: parseFloat((r.total_income ?? 0) as string),
    tenure_months: Number(r.tenure_months ?? 0),
  })) as ClientRosterEntry[];
}

export async function listClientRosterServicesByTenantSlugs(tenantSlugs: string[]): Promise<ClientRosterServiceRow[]> {
  const normalized = Array.from(new Set((tenantSlugs || []).map((s) => sanitizeTenantSlug(s)).filter(Boolean)));
  if (!normalized.length) return [];

  const mapRows = (rows: Array<Record<string, unknown>>) => rows.map((row) => ({
    id: Number(row.id ?? 0),
    tenant_slug: String(row.tenant_slug ?? ""),
    roster_entry_id: row.roster_entry_id == null ? null : Number(row.roster_entry_id),
    client_name: String(row.client_name ?? ""),
    service_name: String(row.service_name ?? ""),
    monthly_amount: Number(row.monthly_amount ?? 0),
    service_start_date: row.service_start_date == null ? null : String(row.service_start_date),
    status: (String(row.status ?? "active") as ClientRosterServiceRow["status"]),
    created_at: String(row.created_at ?? ""),
    updated_at: String(row.updated_at ?? ""),
  }));

  const primary = await supabase
    .from("client_roster_services")
    .select("id, tenant_slug, roster_entry_id, client_name, service_name, monthly_amount, service_start_date, status, created_at, updated_at")
    .in("tenant_slug", normalized)
    .order("client_name", { ascending: true })
    .order("service_name", { ascending: true });

  if (!primary.error) {
    return mapRows((primary.data ?? []) as Array<Record<string, unknown>>);
  }

  const primaryCode = (primary.error as any)?.code;
  // Missing table: gracefully fall back to legacy single-service package field.
  if (primaryCode === "42P01") return [];

  // Legacy schema compatibility: table exists but structured columns are not present yet.
  if (primaryCode === "42703") {
    const legacy = await supabase
      .from("client_roster_services")
      .select("id, tenant_slug, roster_entry_id, client_name, service_name, created_at, updated_at")
      .in("tenant_slug", normalized)
      .order("client_name", { ascending: true })
      .order("service_name", { ascending: true });

    if (legacy.error) {
      const legacyCode = (legacy.error as any)?.code;
      if (legacyCode === "42P01") return [];
      throw new Error(`listClientRosterServicesByTenantSlugs(legacy): ${legacy.error.message}`);
    }

    return mapRows((legacy.data ?? []) as Array<Record<string, unknown>>);
  }

  throw new Error(`listClientRosterServicesByTenantSlugs: ${primary.error.message}`);
}

export async function replaceClientRosterServices(input: {
  tenantSlug: string;
  rosterEntryId?: number | null;
  clientName: string;
  services: ClientRosterServiceInput[];
}): Promise<void> {
  const tenantSlug = sanitizeTenantSlug(input.tenantSlug);
  const clientName = String(input.clientName || "").trim();

  if (!tenantSlug) throw new Error("replaceClientRosterServices: tenantSlug is required");
  if (!clientName) throw new Error("replaceClientRosterServices: clientName is required");

  const payload = (input.services || []).map((s) => ({
    name: String(s.name || "").trim(),
    monthlyAmount: Number(s.monthlyAmount ?? 0),
    startDate: s.startDate ?? null,
    status: s.status,
  }));

  const { error } = await supabase.rpc("replace_client_roster_services", {
    p_tenant_slug: tenantSlug,
    p_roster_entry_id: input.rosterEntryId ?? null,
    p_client_name: clientName,
    p_services: payload,
  });

  if (error) {
    const code = (error as any)?.code;
    if (code === "42P01") throw new Error("client_roster_services table is missing");
    if (code === "42883") throw new Error("replace_client_roster_services function is missing");
    throw new Error(`replaceClientRosterServices.rpc: ${error.message}`);
  }
}

export async function upsertClientRosterEntry(
  slug: string,
  entry: Omit<ClientRosterEntry, "id" | "created_at" | "updated_at">
): Promise<void> {
  const { error } = await supabase
    .from(`${slug}_client_roster`)
    .insert({ ...entry, updated_at: new Date().toISOString() });
  if (error) throw new Error(error.message);
}

export async function updateClientRosterEntry(
  slug: string,
  id: number,
  entry: Partial<Omit<ClientRosterEntry, "id" | "created_at" | "updated_at">>
): Promise<void> {
  const { error } = await supabase
    .from(`${slug}_client_roster`)
    .update({ ...entry, updated_at: new Date().toISOString() })
    .eq("id", id);
  if (error) throw new Error(error.message);
}

export async function deleteClientRosterEntry(slug: string, id: number): Promise<void> {
  const { error } = await supabase
    .from(`${slug}_client_roster`)
    .delete()
    .eq("id", id);
  if (error) throw new Error(error.message);
}

// ─── Team Members ─────────────────────────────────────────────────────────────
export async function getTeamMembers(slug: string): Promise<TeamMember[]> {
  const { data, error } = await supabase
    .from("team_members")
    .select("*")
    .eq("slug", slug)
    .order("name");
  if (error) return [];
  return (data || []) as TeamMember[];
}

export async function addTeamMember(slug: string, name: string): Promise<void> {
  const { error } = await supabase.from("team_members").insert({ slug, name });
  if (error) throw new Error(error.message);
}

export async function deleteTeamMember(slug: string, id: number): Promise<void> {
  const { error } = await supabase.from("team_members").delete().eq("id", id).eq("slug", slug);
  if (error) throw new Error(error.message);
}

export async function getTimeLogsByYear(slug: string, year: number): Promise<TimeLog[]> {
  const { data, error } = await supabase
    .from(`${slug}_time_logs`)
    .select("*")
    .eq("year", year)
    .order("month", { ascending: false })
    .order("hours", { ascending: false });
  if (error) return [];
  return (data || []).map((r: Record<string, unknown>) => ({ ...r, hours: parseFloat(r.hours as string) })) as TimeLog[];
}

// ─── Focus Areas ──────────────────────────────────────────────────────────────
export type FocusArea = {
  id: number;
  slug: string;
  label: string;
};

export async function getFocusAreas(slug: string): Promise<FocusArea[]> {
  const { data, error } = await supabase
    .from("focus_areas")
    .select("*")
    .eq("slug", slug)
    .order("label");
  if (error) return [];
  return (data || []) as FocusArea[];
}

export async function addFocusArea(slug: string, label: string): Promise<void> {
  const { error } = await supabase.from("focus_areas").insert({ slug, label });
  if (error) throw new Error(error.message);
}

export async function deleteFocusArea(slug: string, id: number): Promise<void> {
  const { error } = await supabase.from("focus_areas").delete().eq("id", id).eq("slug", slug);
  if (error) throw new Error(error.message);
}

// ─── Tenant Provisioning ──────────────────────────────────────────────────────

export type ProvisionResult = {
  success: boolean;
  tables_created: string[];
  tables_existed: string[];
  errors: { table: string; error: string }[];
};

/**
 * Provisions all required Supabase tables for a new tenant.
 * Uses raw SQL via the service role client so it can CREATE TABLE IF NOT EXISTS.
 * Safe to call multiple times — idempotent.
 */
export async function provisionTenant(slug: string): Promise<ProvisionResult> {
  // Validate slug — only allow alphanumeric + underscores to prevent SQL injection
  if (!/^[a-z0-9_]+$/.test(slug)) {
    throw new Error(`Invalid slug: "${slug}". Only lowercase letters, numbers, and underscores are allowed.`);
  }

  const result: ProvisionResult = { success: true, tables_created: [], tables_existed: [], errors: [] };

  const tableDefs: { name: string; sql: string }[] = [
    {
      name: `${slug}_chat`,
      sql: `
        CREATE TABLE IF NOT EXISTS ${slug}_chat (
          id              BIGSERIAL PRIMARY KEY,
          sender          TEXT NOT NULL,
          message         TEXT,
          role            TEXT NOT NULL DEFAULT 'client',
          created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
          sender_user_id  INTEGER,
          file_key        TEXT,
          file_url        TEXT,
          file_name       TEXT,
          file_size       BIGINT,
          mime_type       TEXT,
          archive_year    INTEGER,
          archive_month   INTEGER,
          portal_document_id INTEGER,
          thread_id       BIGINT REFERENCES ${slug}_chat(id) ON DELETE CASCADE,
          reply_count     INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_${slug}_chat_created_at ON ${slug}_chat(created_at DESC);
        CREATE INDEX IF NOT EXISTS idx_${slug}_chat_thread_id ON ${slug}_chat(thread_id) WHERE thread_id IS NOT NULL;
        CREATE INDEX IF NOT EXISTS idx_${slug}_chat_fts ON ${slug}_chat USING gin(to_tsvector('english', coalesce(message, '')));
      `,
    },

    {
      name: `${slug}_financials`,
      sql: `
        CREATE TABLE IF NOT EXISTS ${slug}_financials (
          id                   BIGSERIAL PRIMARY KEY,
          year                 INTEGER NOT NULL,
          month                INTEGER NOT NULL,
          revenue              NUMERIC(15,2) NOT NULL DEFAULT 0,
          budget_revenue       NUMERIC(15,2) NOT NULL DEFAULT 0,
          expenses             NUMERIC(15,2) NOT NULL DEFAULT 0,
          budget_expenses      NUMERIC(15,2) NOT NULL DEFAULT 0,
          net_profit           NUMERIC(15,2) NOT NULL DEFAULT 0,
          net_profit_margin    NUMERIC NOT NULL DEFAULT 0,
          cogs_actual          NUMERIC(15,2) NOT NULL DEFAULT 0,
          cogs_budget          NUMERIC(15,2),
          other_income_actual  NUMERIC(15,2) NOT NULL DEFAULT 0,
          other_income_budget  NUMERIC(15,2),
          other_expense_actual NUMERIC(15,2) NOT NULL DEFAULT 0,
          other_expense_budget NUMERIC(15,2),
          source_import_id     UUID,
          source_document_id   UUID,
          summary              TEXT,
          created_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
          updated_at           TIMESTAMPTZ NOT NULL DEFAULT NOW(),
          UNIQUE(year, month)
        );
        CREATE INDEX IF NOT EXISTS idx_${slug}_financials_year_month ON ${slug}_financials(year, month);
      `,
    },
    {
      name: `${slug}_line_items`,
      sql: `
        CREATE TABLE IF NOT EXISTS ${slug}_line_items (
          id          BIGSERIAL PRIMARY KEY,
          year        INTEGER NOT NULL,
          month       INTEGER NOT NULL,
          category    TEXT NOT NULL,
          label       TEXT NOT NULL,
          amount      NUMERIC(15,2) NOT NULL DEFAULT 0,
          type        TEXT NOT NULL DEFAULT 'expense',
          created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
          updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
        );
        CREATE INDEX IF NOT EXISTS idx_${slug}_line_items_year_month ON ${slug}_line_items(year, month);
      `,
    },
    {
      name: `${slug}_coaching_notes`,
      sql: `
        CREATE TABLE IF NOT EXISTS ${slug}_coaching_notes (
          id          BIGSERIAL PRIMARY KEY,
          year        INTEGER NOT NULL,
          quarter     INTEGER NOT NULL,
          content     TEXT NOT NULL DEFAULT '',
          updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
          UNIQUE(year, quarter)
        );
      `,
    },
    {
      name: `${slug}_coaching_items`,
      sql: `
        CREATE TABLE IF NOT EXISTS ${slug}_coaching_items (
          id          BIGSERIAL PRIMARY KEY,
          year        INTEGER NOT NULL,
          quarter     INTEGER NOT NULL,
          text        TEXT NOT NULL,
          completed   BOOLEAN NOT NULL DEFAULT FALSE,
          created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
          updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
        );
        CREATE INDEX IF NOT EXISTS idx_${slug}_coaching_items_year_quarter ON ${slug}_coaching_items(year, quarter);
      `,
    },
    {
      name: `${slug}_kpi_metrics`,
      sql: `
        CREATE TABLE IF NOT EXISTS ${slug}_kpi_metrics (
          id          BIGSERIAL PRIMARY KEY,
          year        INTEGER NOT NULL,
          month       INTEGER NOT NULL,
          label       TEXT NOT NULL,
          value       NUMERIC(15,2) NOT NULL DEFAULT 0,
          target      NUMERIC(15,2),
          unit        TEXT,
          category    TEXT,
          created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
          updated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
        );
        CREATE INDEX IF NOT EXISTS idx_${slug}_kpi_metrics_year_month ON ${slug}_kpi_metrics(year, month);
      `,
    },
    {
      name: `${slug}_sales_tracker`,
      sql: `
        CREATE TABLE IF NOT EXISTS ${slug}_sales_tracker (
          id              BIGSERIAL PRIMARY KEY,
          year            INTEGER NOT NULL,
          month           INTEGER NOT NULL,
          label           TEXT NOT NULL,
          actual          NUMERIC(15,2) NOT NULL DEFAULT 0,
          target          NUMERIC(15,2),
          category        TEXT,
          created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
          updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
        );
        CREATE INDEX IF NOT EXISTS idx_${slug}_sales_tracker_year_month ON ${slug}_sales_tracker(year, month);
      `,
    },
    // Legacy `${slug}_time_intelligence` table creation removed.
    // Time tracking now uses global tables (`time_logs` / `time_entries`) with tenant scoping.
    {
      name: `${slug}_ai_summaries`,
      sql: `
        CREATE TABLE IF NOT EXISTS ${slug}_ai_summaries (
          id            BIGSERIAL PRIMARY KEY,
          year          INTEGER NOT NULL,
          month         INTEGER NOT NULL,
          content       TEXT NOT NULL DEFAULT '',
          generated_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
          UNIQUE(year, month)
        );
      `,
    },
    {
      name: `${slug}_client_roster`,
      sql: `
        CREATE TABLE IF NOT EXISTS ${slug}_client_roster (
          id              BIGSERIAL PRIMARY KEY,
          name            TEXT NOT NULL,
          service         TEXT,
          tenure_months   INTEGER NOT NULL DEFAULT 0,
          ltv             NUMERIC(15,2) NOT NULL DEFAULT 0,
          status          TEXT NOT NULL DEFAULT 'active',
          notes           TEXT,
          created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
          updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
        );
      `,
    },
  ];

  for (const def of tableDefs) {
    try {
      // Check if table already exists
      const { error: checkError } = await supabase
        .from(def.name)
        .select("id")
        .limit(1);

      if (!checkError) {
        // Table exists (no error means it's accessible)
        result.tables_existed.push(def.name);
        continue;
      }

      // Table doesn't exist — create it using rpc exec_sql
      const { error: createError } = await supabase.rpc("exec_sql", { sql: def.sql });
      if (createError) {
        result.errors.push({ table: def.name, error: createError.message });
        result.success = false;
      } else {
        result.tables_created.push(def.name);
      }
    } catch (e: unknown) {
      const msg = e instanceof Error ? e.message : String(e);
      result.errors.push({ table: def.name, error: msg });
      result.success = false;
    }
  }

  return result;
}

// ─── Staff / Team Management ──────────────────────────────────────────────────

export const STAFF_ROLES: StaffRole[] = [
  "admin",
  "accounting_manager",
  "tax_manager",
  "accountant",
];

export const STAFF_ROLE_LABELS: Record<StaffRole, string> = {
  admin: "Admin",
  accounting_manager: "Accounting Manager",
  tax_manager: "Tax Manager",
  accountant: "Accountant",
};

export type StaffListItem = PortalUser & {
  assigned_client_count: number;
  previous_assignment_count: number;
};

export function isPortalUserActive(user: Pick<PortalUser, "status"> | null | undefined): boolean {
  return !!user && (user.status ?? "active") === "active";
}

/** List all staff members (non-client portal_users) */
export async function listStaff(): Promise<StaffListItem[]> {
  const { data, error } = await supabase
    .from("portal_users")
    .select("*")
    .in("role", STAFF_ROLES)
    .order("created_at", { ascending: true });
  if (error) throw new Error(`listStaff: ${error.message}`);

  const staffRows = (data ?? []) as PortalUser[];
  const staffIds = Array.from(new Set(staffRows.map((s) => Number(s.id)).filter((id) => Number.isFinite(id) && id > 0)));

  let assignmentCounts = new Map<number, number>();
  if (staffIds.length > 0) {
    const { data: assignmentRows, error: assignmentError } = await supabase
      .from("staff_client_assignments")
      .select("staff_id")
      .in("staff_id", staffIds);
    if (assignmentError) throw new Error(`listStaff.assignments: ${assignmentError.message}`);

    for (const row of (assignmentRows ?? []) as Array<{ staff_id: number | null }>) {
      const sid = Number(row.staff_id ?? 0);
      if (!sid) continue;
      assignmentCounts.set(sid, (assignmentCounts.get(sid) ?? 0) + 1);
    }
  }

  let previousCounts = new Map<number, number>();
  if (staffIds.length > 0) {
    const { data: eventRows, error: eventError } = await supabase
      .from("staff_deactivation_events")
      .select("staff_user_id,snapshot_count,status,deactivated_at")
      .in("staff_user_id", staffIds)
      .order("deactivated_at", { ascending: false });

    if (!eventError) {
      for (const row of (eventRows ?? []) as Array<{ staff_user_id: number | null; snapshot_count: number | null; status: string | null }>) {
        const sid = Number(row.staff_user_id ?? 0);
        if (!sid) continue;
        if (previousCounts.has(sid)) continue;
        previousCounts.set(sid, Number(row.snapshot_count ?? 0));
      }
    }
  }

  return staffRows.map((staff) => ({
    ...staff,
    status: (staff.status ?? "active") as PortalUserStatus,
    assigned_client_count: assignmentCounts.get(Number(staff.id)) ?? 0,
    previous_assignment_count: previousCounts.get(Number(staff.id)) ?? 0,
  }));
}

/** Get a single staff member by id */
export async function getStaffById(id: number): Promise<PortalUser | null> {
  const { data, error } = await supabase
    .from("portal_users")
    .select("*")
    .eq("id", id)
    .single();
  if (error) return null;
  return data as PortalUser;
}

/** Create a new staff member (supabase_uid filled in later after auth invite) */
export async function createStaffMember(params: {
  email: string;
  name: string;
  role: StaffRole;
}): Promise<PortalUser> {
  const { data, error } = await supabase
    .from("portal_users")
    .insert({
      email: params.email,
      name: params.name,
      role: params.role,
      tenant_slug: null,
      must_reset_password: true,
      status: "active",
      deactivated_at: null,
      deactivated_by: null,
      last_deactivation_event_id: null,
    })
    .select()
    .single();
  if (error) throw new Error(`createStaffMember: ${error.message}`);
  return data as PortalUser;
}

/** Update a staff member's role and/or name */
export async function updateStaffMember(
  id: number,
  updates: Partial<{ name: string; role: StaffRole }>
): Promise<PortalUser> {
  const { data, error } = await supabase
    .from("portal_users")
    .update({ ...updates, updated_at: new Date().toISOString() })
    .eq("id", id)
    .select()
    .single();
  if (error) throw new Error(`updateStaffMember: ${error.message}`);
  return data as PortalUser;
}

/** Remove a staff member from portal_users */
export async function removeStaffMember(id: number): Promise<void> {
  const { error } = await supabase
    .from("portal_users")
    .delete()
    .eq("id", id);
  if (error) throw new Error(`removeStaffMember: ${error.message}`);
}

/** Get all client assignments for a staff member */
export async function getStaffAssignments(staffId: number): Promise<StaffAssignment[]> {
  const { data, error } = await supabase
    .from("staff_client_assignments")
    .select("*")
    .eq("staff_id", staffId)
    .order("assigned_at", { ascending: true });
  if (error) throw new Error(`getStaffAssignments: ${error.message}`);
  return (data ?? []) as StaffAssignment[];
}

/** Get all staff assigned to a specific tenant */
export async function getAssignedStaff(tenantSlug: string): Promise<PortalUser[]> {
  const { data, error } = await supabase
    .from("staff_client_assignments")
    .select("staff_id, portal_users(*)")
    .eq("tenant_slug", tenantSlug);
  if (error) throw new Error(`getAssignedStaff: ${error.message}`);
  return ((data ?? []).map((r: Record<string, unknown>) => r.portal_users).filter(Boolean)) as PortalUser[];
}

/** Assign a staff member to a client tenant */
export async function assignStaffToClient(staffId: number, tenantSlug: string, actorUserId: number): Promise<void> {
  const safeSlug = sanitizeTenantSlug(tenantSlug);

  const { error } = await supabase.rpc("assign_staff_to_client_locked", {
    p_staff_user_id: staffId,
    p_tenant_slug: safeSlug,
    p_actor_user_id: actorUserId,
  });

  if (error) throw new Error(`assignStaffToClient: ${error.message}`);
}

/** Remove a staff member from a client tenant */
export async function unassignStaffFromClient(staffId: number, tenantSlug: string): Promise<void> {
  const { error } = await supabase
    .from("staff_client_assignments")
    .delete()
    .eq("staff_id", staffId)
    .eq("tenant_slug", tenantSlug);
  if (error) throw new Error(`unassignStaffFromClient: ${error.message}`);
}

export async function deactivateStaffMember(staffUserId: number, actorUserId: number): Promise<{ deactivation_event_id: string; assignment_count: number }> {
  const { data, error } = await supabase.rpc("deactivate_staff_member", {
    p_staff_user_id: staffUserId,
    p_actor_user_id: actorUserId,
  });

  if (error) throw new Error(`deactivateStaffMember: ${error.message}`);
  const row = Array.isArray(data) ? data[0] : null;
  if (!row?.deactivation_event_id) throw new Error("deactivateStaffMember: missing deactivation event id");

  return {
    deactivation_event_id: String(row.deactivation_event_id),
    assignment_count: Number(row.assignment_count ?? 0),
  };
}

export async function previewStaffReactivation(staffUserId: number): Promise<StaffReactivationPreviewItem[]> {
  const { data, error } = await supabase.rpc("preview_staff_reactivation", {
    p_staff_user_id: staffUserId,
  });

  if (error) throw new Error(`previewStaffReactivation: ${error.message}`);

  return ((data ?? []) as Array<any>).map((row) => ({
    tenant_slug: String(row.tenant_slug ?? ""),
    tenant_name: row.tenant_name == null ? null : String(row.tenant_name),
    classification: String(row.classification ?? "client_inactive_or_missing") as StaffReactivationPreviewItem["classification"],
    blocking_staff_ids: Array.isArray(row.blocking_staff_ids) ? row.blocking_staff_ids.map((v: any) => Number(v)).filter((n: number) => Number.isFinite(n) && n > 0) : [],
    blocking_staff_names: Array.isArray(row.blocking_staff_names) ? row.blocking_staff_names.map((v: any) => String(v)) : [],
  }));
}

export async function reactivateStaffMember(staffUserId: number, actorUserId: number): Promise<{
  deactivation_event_id: string;
  restored_count: number;
  skipped_conflict_count: number;
  skipped_ineligible_count: number;
  skipped_missing_count: number;
}> {
  const { data, error } = await supabase.rpc("reactivate_staff_member", {
    p_staff_user_id: staffUserId,
    p_actor_user_id: actorUserId,
  });

  if (error) throw new Error(`reactivateStaffMember: ${error.message}`);
  const row = Array.isArray(data) ? data[0] : null;
  if (!row?.deactivation_event_id) throw new Error("reactivateStaffMember: missing deactivation event id");

  return {
    deactivation_event_id: String(row.deactivation_event_id),
    restored_count: Number(row.restored_count ?? 0),
    skipped_conflict_count: Number(row.skipped_conflict_count ?? 0),
    skipped_ineligible_count: Number(row.skipped_ineligible_count ?? 0),
    skipped_missing_count: Number(row.skipped_missing_count ?? 0),
  };
}

export async function listPendingAssignmentSnapshots(staffUserId: number): Promise<StaffDeactivationSnapshotRow[]> {
  const { data: userRow, error: userError } = await supabase
    .from("portal_users")
    .select("last_deactivation_event_id")
    .eq("id", staffUserId)
    .maybeSingle();

  if (userError) throw new Error(`listPendingAssignmentSnapshots.userLookup: ${userError.message}`);
  const eventId = userRow?.last_deactivation_event_id;
  if (!eventId) return [];

  const { data, error } = await supabase
    .from("staff_assignment_snapshots")
    .select("id,deactivation_event_id,staff_user_id,tenant_slug,original_assigned_at,snapshot_at,restoration_status,restoration_reason,restored_at")
    .eq("staff_user_id", staffUserId)
    .eq("deactivation_event_id", eventId)
    .order("id", { ascending: true });

  if (error) throw new Error(`listPendingAssignmentSnapshots: ${error.message}`);
  return (data ?? []) as StaffDeactivationSnapshotRow[];
}

export async function listActiveAccountantsByTenant(tenantSlug: string): Promise<Array<{ id: number; name: string | null; email: string | null; role: string }>> {
  const { data, error } = await supabase
    .from("staff_client_assignments")
    .select("staff_id, portal_users(id,name,email,role,status)")
    .eq("tenant_slug", tenantSlug);

  if (error) throw new Error(`listActiveAccountantsByTenant: ${error.message}`);

  const out: Array<{ id: number; name: string | null; email: string | null; role: string }> = [];
  for (const row of (data ?? []) as Array<any>) {
    const u = row.portal_users as any;
    if (!u) continue;
    const status = String(u.status ?? "active");
    const role = String(u.role ?? "");
    if (status !== "active") continue;
    if (!(["accountant", "accounting_manager", "tax_manager"] as const).includes(role as any)) continue;
    out.push({ id: Number(u.id), name: u.name ?? null, email: u.email ?? null, role });
  }

  return out;
}

export async function countActiveAdmins(): Promise<number> {
  const { count, error } = await supabase
    .from("portal_users")
    .select("id", { head: true, count: "exact" })
    .eq("role", "admin")
    .eq("status", "active");

  if (error) throw new Error(`countActiveAdmins: ${error.message}`);
  return Number(count ?? 0);
}

export async function listStaffAssignmentSnapshots(staffUserId: number): Promise<StaffDeactivationSnapshotRow[]> {
  const { data, error } = await supabase
    .from("staff_assignment_snapshots")
    .select("id,deactivation_event_id,staff_user_id,tenant_slug,original_assigned_at,snapshot_at,restoration_status,restoration_reason,restored_at")
    .eq("staff_user_id", staffUserId)
    .order("snapshot_at", { ascending: false })
    .order("id", { ascending: true });

  if (error) throw new Error(`listStaffAssignmentSnapshots: ${error.message}`);
  return (data ?? []) as StaffDeactivationSnapshotRow[];
}

export async function listTenantLookupBySlugs(slugs: string[]): Promise<Map<string, { company_name: string; is_active: boolean }>> {
  const cleaned = Array.from(new Set(slugs.map((s) => sanitizeTenantSlug(s)).filter(Boolean)));
  if (!cleaned.length) return new Map();

  const { data, error } = await supabase
    .from("portal_tenants")
    .select("slug,company_name,is_active")
    .in("slug", cleaned);

  if (error) throw new Error(`listTenantLookupBySlugs: ${error.message}`);

  return new Map(
    ((data ?? []) as Array<{ slug: string; company_name: string; is_active: boolean }>).map((row) => [
      sanitizeTenantSlug(row.slug),
      { company_name: row.company_name, is_active: row.is_active },
    ]),
  );
}

export async function listTenantMembers(tenantSlug: string): Promise<TenantMember[]> {
  const safeSlug = sanitizeTenantSlug(tenantSlug);

  type TenantUserSelectRow = {
    id: number | string;
    email: string | null;
    name: string | null;
    role: UserRole | null;
    tenant_slug: string | null;
    invite_sent_at?: string | null;
    invite_accepted?: boolean | null;
  };

  // 1) Direct tenant-linked members (client users and any explicitly tenant-bound users)
  const withInviteUsers = await supabase
    .from("portal_users")
    .select("id,email,name,role,tenant_slug,invite_sent_at,invite_accepted")
    .eq("tenant_slug", safeSlug)
    .order("created_at", { ascending: true });

  const usersResult =
    withInviteUsers.error &&
    (isMissingColumnError(withInviteUsers.error, "invite_sent_at") ||
      isMissingColumnError(withInviteUsers.error, "invite_accepted"))
      ? await supabase
          .from("portal_users")
          .select("id,email,name,role,tenant_slug")
          .eq("tenant_slug", safeSlug)
          .order("created_at", { ascending: true })
      : withInviteUsers;

  if (usersResult.error) {
    throw new Error(`listTenantMembers.portal_users: ${usersResult.error.message}`);
  }

  // 2) Workspace access memberships from client_workspace_access (owners + members)
  const workspaceAccess = await supabase
    .from("client_workspace_access")
    .select("portal_user_id, access_type, access_grant_source")
    .eq("tenant_slug", safeSlug)
    .is("deleted_at", null);

  if (workspaceAccess.error) {
    throw new Error(`listTenantMembers.client_workspace_access: ${workspaceAccess.error.message}`);
  }

  // Historical soft-deleted memberships for this tenant.
  // Used only to suppress explicitly removed client rows that would otherwise linger via legacy tenant_slug linkage.
  const removedWorkspaceAccess = await supabase
    .from("client_workspace_access")
    .select("portal_user_id")
    .eq("tenant_slug", safeSlug)
    .not("deleted_at", "is", null);

  if (removedWorkspaceAccess.error) {
    throw new Error(`listTenantMembers.client_workspace_access_removed: ${removedWorkspaceAccess.error.message}`);
  }

  const workspaceAccessRows = (workspaceAccess.data ?? []) as Array<{ portal_user_id: number | null; access_type: "owner" | "member" | null; access_grant_source?: TenantAccessGrantSource | null }>;
  const removedWorkspaceAccessRows = (removedWorkspaceAccess.data ?? []) as Array<{ portal_user_id: number | null }>;
  const removedWorkspaceUserIds = new Set<number>(
    removedWorkspaceAccessRows.map((row) => Number(row.portal_user_id ?? 0)).filter((id) => id > 0),
  );

  const workspaceAccessByUserId = new Map<number, "owner" | "member">();
  const workspaceGrantSourceByUserId = new Map<number, TenantAccessGrantSource | null>();
  for (const row of workspaceAccessRows) {
    const uid = Number(row.portal_user_id ?? 0);
    if (!uid) continue;
    const accessType = row.access_type === "owner" ? "owner" : "member";
    const grantSource = (row.access_grant_source ?? null) as TenantAccessGrantSource | null;
    const existing = workspaceAccessByUserId.get(uid);
    if (!existing || accessType === "owner") {
      workspaceAccessByUserId.set(uid, accessType);
      workspaceGrantSourceByUserId.set(uid, grantSource);
      continue;
    }
    if (!workspaceGrantSourceByUserId.has(uid)) {
      workspaceGrantSourceByUserId.set(uid, grantSource);
    }
  }

  const workspaceUserIds = Array.from(workspaceAccessByUserId.keys());

  let workspaceUsers: TenantUserSelectRow[] = [];
  if (workspaceUserIds.length > 0) {
    const withInviteWorkspaceUsers = await supabase
      .from("portal_users")
      .select("id,email,name,role,tenant_slug,invite_sent_at,invite_accepted")
      .in("id", workspaceUserIds);

    const workspaceUsersResult =
      withInviteWorkspaceUsers.error &&
      (isMissingColumnError(withInviteWorkspaceUsers.error, "invite_sent_at") ||
        isMissingColumnError(withInviteWorkspaceUsers.error, "invite_accepted"))
        ? await supabase
            .from("portal_users")
            .select("id,email,name,role,tenant_slug")
            .in("id", workspaceUserIds)
        : withInviteWorkspaceUsers;

    if (workspaceUsersResult.error) {
      throw new Error(`listTenantMembers.workspace_users: ${workspaceUsersResult.error.message}`);
    }

    workspaceUsers = (workspaceUsersResult.data ?? []) as unknown as TenantUserSelectRow[];
  }

  // 2b) Latest invite-by-email rows for this tenant (used for accurate pending/accepted lifecycle display)
  const latestInviteByEmail = new Map<string, PortalInviteRow>();
  const { data: inviteRows, error: inviteRowsError } = await supabase
    .from("portal_invites")
    .select("invite_token,email,tenant_slug,status,expires_at,revoked_at,used_at,created_at,updated_at,accepted_at")
    .eq("tenant_slug", safeSlug)
    .order("created_at", { ascending: false });

  if (inviteRowsError) {
    const fallback = await supabase
      .from("portal_invites")
      .select("invite_token,email,tenant_slug,status,expires_at,revoked_at,created_at,updated_at")
      .eq("tenant_slug", safeSlug)
      .order("created_at", { ascending: false });

    if (fallback.error) {
      throw new Error(`listTenantMembers.portal_invites: ${fallback.error.message}`);
    }

    for (const row of ((fallback.data ?? []) as PortalInviteRow[])) {
      const email = String(row.email || "").trim().toLowerCase();
      if (!email || latestInviteByEmail.has(email)) continue;
      latestInviteByEmail.set(email, row);
    }
  } else {
    for (const row of ((inviteRows ?? []) as PortalInviteRow[])) {
      const email = String(row.email || "").trim().toLowerCase();
      if (!email || latestInviteByEmail.has(email)) continue;
      latestInviteByEmail.set(email, row);
    }
  }

  const inviteEmails = Array.from(latestInviteByEmail.entries())
    .filter(([, invite]) => isValidPendingTenantInvite(invite))
    .map(([email]) => email);

  let inviteUsers: TenantUserSelectRow[] = [];
  if (inviteEmails.length > 0) {
    const withInviteInviteUsers = await supabase
      .from("portal_users")
      .select("id,email,name,role,tenant_slug,invite_sent_at,invite_accepted")
      .in("email", inviteEmails);

    const inviteUsersResult =
      withInviteInviteUsers.error &&
      (isMissingColumnError(withInviteInviteUsers.error, "invite_sent_at") ||
        isMissingColumnError(withInviteInviteUsers.error, "invite_accepted"))
        ? await supabase
            .from("portal_users")
            .select("id,email,name,role,tenant_slug")
            .in("email", inviteEmails)
        : withInviteInviteUsers;

    if (inviteUsersResult.error) {
      throw new Error(`listTenantMembers.invite_users: ${inviteUsersResult.error.message}`);
    }

    inviteUsers = (inviteUsersResult.data ?? []) as unknown as TenantUserSelectRow[];
  }

  // 3) Staff assignments for this tenant (query IDs first to avoid FK-join dependency issues)
  const assignments = await supabase
    .from("staff_client_assignments")
    .select("staff_id")
    .eq("tenant_slug", safeSlug);

  if (assignments.error) {
    throw new Error(`listTenantMembers.staff_client_assignments: ${assignments.error.message}`);
  }

  const staffIds = Array.from(
    new Set(
      ((assignments.data ?? []) as Array<{ staff_id: number | null }>).map((r) => Number(r.staff_id ?? 0)).filter((id) => id > 0)
    )
  );

  let assignedStaffUsers: TenantUserSelectRow[] = [];
  if (staffIds.length > 0) {
    const withInviteStaff = await supabase
      .from("portal_users")
      .select("id,email,name,role,tenant_slug,invite_sent_at,invite_accepted")
      .in("id", staffIds);

    const staffResult =
      withInviteStaff.error &&
      (isMissingColumnError(withInviteStaff.error, "invite_sent_at") ||
        isMissingColumnError(withInviteStaff.error, "invite_accepted"))
        ? await supabase
            .from("portal_users")
            .select("id,email,name,role,tenant_slug")
            .in("id", staffIds)
        : withInviteStaff;

    if (staffResult.error) {
      throw new Error(`listTenantMembers.assigned_staff_users: ${staffResult.error.message}`);
    }

    assignedStaffUsers = (staffResult.data ?? []) as unknown as TenantUserSelectRow[];
  }

  // 4) Global leadership members included in every workspace group chat.
  const withInviteGlobal = await supabase
    .from("portal_users")
    .select("id,email,name,role,tenant_slug,invite_sent_at,invite_accepted")
    .in("role", ["admin", "accounting_manager", "tax_manager"])
    .order("name", { ascending: true });

  const globalResult =
    withInviteGlobal.error &&
    (isMissingColumnError(withInviteGlobal.error, "invite_sent_at") ||
      isMissingColumnError(withInviteGlobal.error, "invite_accepted"))
      ? await supabase
          .from("portal_users")
          .select("id,email,name,role,tenant_slug")
          .in("role", ["admin", "accounting_manager", "tax_manager"])
          .order("name", { ascending: true })
      : withInviteGlobal;

  if (globalResult.error) {
    throw new Error(`listTenantMembers.global_staff: ${globalResult.error.message}`);
  }

  const globalLeadershipUsers = (globalResult.data ?? []) as unknown as TenantUserSelectRow[];

  const tenantUsers = (usersResult.data ?? []) as unknown as TenantUserSelectRow[];
  const map = new Map<number, TenantMember>();

  for (const u of tenantUsers) {
    const id = Number(u.id ?? 0);
    if (!id) continue;

    const email = String(u.email ?? "").trim().toLowerCase();
    const latestInvite = email ? latestInviteByEmail.get(email) ?? null : null;
    const hasValidPendingInvite = isValidPendingTenantInvite(latestInvite);
    const hasWorkspaceAccess = workspaceAccessByUserId.has(id);
    const hasExplicitRemovedHistory = removedWorkspaceUserIds.has(id);

    // Preserve legacy client visibility by default, but let explicit tenant-specific removal win.
    // A removed client may still appear if they currently have active access or a valid pending invite.
    if (
      (u.role ?? "client") === "client" &&
      hasExplicitRemovedHistory &&
      !hasWorkspaceAccess &&
      !hasValidPendingInvite
    ) {
      continue;
    }

    map.set(id, {
      id,
      email: String(u.email ?? ""),
      name: u.name ?? null,
      role: (u.role ?? "client") as UserRole,
      tenant_slug: u.tenant_slug ?? null,
      invite_sent_at: u.invite_sent_at ?? null,
      invite_accepted: Boolean(u.invite_accepted),
      has_workspace_access: hasWorkspaceAccess,
      access_grant_source: workspaceGrantSourceByUserId.get(id) ?? null,
      source: "tenant_user",
    });
  }

  for (const u of workspaceUsers) {
    const id = Number(u.id ?? 0);
    if (!id) continue;
    if (map.has(id)) continue;

    const accessType = workspaceAccessByUserId.get(id) ?? "member";

    map.set(id, {
      id,
      email: String(u.email ?? ""),
      name: u.name ?? null,
      role: (u.role ?? "client") as UserRole,
      tenant_slug: safeSlug,
      invite_sent_at: u.invite_sent_at ?? null,
      invite_accepted: Boolean(u.invite_accepted),
      has_workspace_access: true,
      access_grant_source: workspaceGrantSourceByUserId.get(id) ?? null,
      source: accessType === "owner" ? "workspace_owner" : "workspace_member",
    });
  }

  for (const u of inviteUsers) {
    const id = Number(u.id ?? 0);
    if (!id) continue;
    if (map.has(id)) continue;

    map.set(id, {
      id,
      email: String(u.email ?? ""),
      name: u.name ?? null,
      role: (u.role ?? "client") as UserRole,
      tenant_slug: safeSlug,
      invite_sent_at: u.invite_sent_at ?? null,
      invite_accepted: Boolean(u.invite_accepted),
      has_workspace_access: false,
      access_grant_source: null,
      source: "tenant_user",
    });
  }

  for (const u of assignedStaffUsers) {
    const id = Number(u.id ?? 0);
    if (!id) continue;
    if (map.has(id)) continue;

    map.set(id, {
      id,
      email: String(u.email ?? ""),
      name: u.name ?? null,
      role: (u.role ?? "accountant") as UserRole,
      tenant_slug: safeSlug,
      invite_sent_at: u.invite_sent_at ?? null,
      invite_accepted: Boolean(u.invite_accepted),
      access_grant_source: null,
      source: "staff_assignment",
    });
  }

  for (const u of globalLeadershipUsers) {
    const id = Number(u.id ?? 0);
    if (!id) continue;
    if (map.has(id)) continue;

    map.set(id, {
      id,
      email: String(u.email ?? ""),
      name: u.name ?? null,
      role: (u.role ?? "admin") as UserRole,
      tenant_slug: safeSlug,
      invite_sent_at: u.invite_sent_at ?? null,
      invite_accepted: Boolean(u.invite_accepted),
      access_grant_source: null,
      source: "global_staff",
    });
  }

  const members = Array.from(map.values());
  const nowMs = Date.now();

  for (const member of members) {
    const latestInvite = member.email
      ? latestInviteByEmail.get(String(member.email || "").trim().toLowerCase()) ?? null
      : null;

    member.invite_status = resolveTenantMemberInviteStatus({
      latestInvite,
      hasWorkspaceAccess: Boolean(member.has_workspace_access),
      source: member.source,
      nowMs,
    });

    member.access_status = resolveTenantMemberAccessStatus({
      source: member.source,
      hasWorkspaceAccess: Boolean(member.has_workspace_access),
      accessGrantSource: member.access_grant_source ?? null,
      inviteStatus: member.invite_status,
    });
  }

  return members;
}

export async function upsertTenantMember(params: {
  tenantSlug: string;
  fullName: string;
  email: string;
  title?: string;
  portalOrigin?: string;
}): Promise<{
  member: PortalUser;
  invited: boolean;
  inviteError?: string;
  granted?: boolean;
  grantError?: string;
  notificationSent?: boolean;
  notificationError?: string;
}> {
  const safeSlug = sanitizeTenantSlug(params.tenantSlug);
  const normalizedEmail = params.email.trim().toLowerCase();

  const existing = await getPortalUserByEmail(normalizedEmail);

  // Authoritative "existing verified/established client" criteria:
  // - existing portal user row
  // - client role
  // - active status
  // - linked Supabase auth identity (supabase_uid)
  // - verified Supabase auth user
  // This avoids granting solely from email existence or local portal row presence.
  const isExistingVerifiedClient = isEligibleExistingClientForImmediateGrant(existing) &&
    await isSupabaseAuthUserVerified(String(existing?.supabase_uid ?? ""));

  // Preserve existing global profile fields for existing users.
  // Do not overwrite role/default tenant just because they were invited to another business.
  const member = await upsertPortalUser({
    email: normalizedEmail,
    name: existing?.name ?? params.fullName,
    role: existing?.role ?? "client",
    tenant_slug: existing?.tenant_slug ?? null,
    must_reset_password: existing?.must_reset_password ?? true,
    invite_accepted: existing?.invite_accepted ?? false,
  });

  if (!member) throw new Error("Failed to upsert member");

  // Existing verified clients: immediate tenant-specific grant (idempotent).
  // New/unverified clients: preserve invite + onboarding.
  if (isExistingVerifiedClient) {
    try {
      const grant = await grantClientWorkspaceAccessAdminAtomic({
        portalUserId: member.id,
        tenantSlug: safeSlug,
      });

      if (!grant.applied) {
        throw new Error(`grant_atomic: ${grant.reason ?? "not_applied"}`);
      }

      await ensureClientPrimaryWorkspace(member.id);

      // Informational notification only. Do not create setup invitation records.
      const tenant = await getTenantBySlug(safeSlug);
      const workspaceName = tenant?.company_name ?? safeSlug;
      const notification = await sendWorkspaceAccessNotificationEmail({
        email: normalizedEmail,
        workspaceName,
        portalOrigin: params.portalOrigin,
      });

      return {
        member,
        invited: false,
        granted: true,
        notificationSent: notification.sent,
        notificationError: notification.sent ? undefined : notification.error ?? "Notification failed",
      };
    } catch (error) {
      return {
        member,
        invited: false,
        granted: false,
        grantError: error instanceof Error ? error.message : "Grant failed",
      };
    }
  }

  const redirectTo = getInviteRedirectTo(params.portalOrigin);
  const tenant = await getTenantBySlug(safeSlug);
  const workspaceName = tenant?.company_name ?? safeSlug;
  const invite = await inviteClientByEmail(normalizedEmail, workspaceName, safeSlug, redirectTo, params.fullName, params.portalOrigin);

  return {
    member,
    invited: invite.sent,
    inviteError: invite.sent ? undefined : invite.error ?? "Invite failed",
    granted: false,
  };
}

export async function resendTenantMemberInvite(params: {
  tenantSlug: string;
  email: string;
  fullName?: string | null;
  portalOrigin?: string;
}): Promise<{ sent: boolean; error?: string }> {
  const safeSlug = sanitizeTenantSlug(params.tenantSlug);
  const redirectTo = getInviteRedirectTo(params.portalOrigin);
  const tenant = await getTenantBySlug(safeSlug);
  const workspaceName = tenant?.company_name ?? safeSlug;
  const normalizedEmail = params.email.trim().toLowerCase();

  const result = await inviteClientByEmail(
    normalizedEmail,
    workspaceName,
    safeSlug,
    redirectTo,
    params.fullName ?? params.email,
    params.portalOrigin,
    { returnInviteToken: true },
  );

  if (!result.sent) {
    return result;
  }

  if (result.inviteToken) {
    try {
      await revokeOtherPendingInvitesForEmailAndTenant({
        email: normalizedEmail,
        tenantSlug: safeSlug,
        keepInviteToken: result.inviteToken,
      });
    } catch (error) {
      // Compensating rollback: if older-token revocation fails, revoke the newly-created pending invite too.
      // This avoids leaving multiple simultaneously usable pending tokens.
      const rollbackErr = await revokeInviteByToken(result.inviteToken)
        .then(() => null)
        .catch((e) => e as Error);

      const base = error instanceof Error ? error.message : "Failed to revoke older pending invites";
      if (rollbackErr) {
        return {
          sent: false,
          error: `${base}; rollback_failed=${rollbackErr.message}`,
        };
      }

      return {
        sent: false,
        error: `${base}; replacement_invite_revoked=true`,
      };
    }
  }

  return { sent: true };
}

export async function revokePendingInvitesForEmailAndTenant(email: string, tenantSlug: string): Promise<void> {
  const normalizedEmail = String(email || "").trim().toLowerCase();
  const safeSlug = sanitizeTenantSlug(tenantSlug);
  if (!normalizedEmail || !safeSlug) return;

  const nowIso = new Date().toISOString();
  const { error } = await supabase
    .from("portal_invites")
    .update({ status: "revoked", revoked_at: nowIso, updated_at: nowIso })
    .eq("email", normalizedEmail)
    .eq("tenant_slug", safeSlug)
    .eq("invite_type", "client")
    .is("service_type", null)
    .is("intended_portal_user_id", null)
    .eq("status", "pending")
    .is("revoked_at", null);

  if (error) {
    // Backward-compatible fallback if updated_at column is unavailable.
    const fallback = await supabase
      .from("portal_invites")
      .update({ status: "revoked", revoked_at: nowIso })
      .eq("email", normalizedEmail)
      .eq("tenant_slug", safeSlug)
      .eq("invite_type", "client")
      .is("service_type", null)
      .is("intended_portal_user_id", null)
      .eq("status", "pending")
      .is("revoked_at", null);

    if (fallback.error) {
      throw new Error(`revokePendingInvitesForEmailAndTenant: ${fallback.error.message}`);
    }
  }
}

export async function removeTenantMember(params: {
  tenantSlug: string;
  memberId: number;
}): Promise<void> {
  const safeSlug = sanitizeTenantSlug(params.tenantSlug);
  const tenant = await getTenantBySlug(safeSlug);
  if (!tenant) throw new Error("removeTenantMember: tenant not found");

  const { data: member, error } = await supabase
    .from("portal_users")
    .select("id, role, email")
    .eq("id", params.memberId)
    .single();

  if (error || !member) throw new Error(`removeTenantMember: member not found`);

  if (isDesignatedPrimaryBusinessOwnerForTenant({ tenant, memberEmail: String((member as any).email ?? "") })) {
    throw new Error("removeTenantMember: designated_owner_protected");
  }

  if ((member.role as UserRole) === "client") {
    const { data: rpcData, error: rpcError } = await supabase.rpc("remove_client_workspace_membership_atomic", {
      p_portal_user_id: params.memberId,
      p_tenant_slug: safeSlug,
    });

    if (rpcError) {
      throw new Error(`removeTenantMember.rpc: ${rpcError.message}`);
    }

    const row = Array.isArray(rpcData) ? rpcData[0] : rpcData;
    const applied = row && typeof row === "object" ? Boolean((row as Record<string, unknown>).applied) : false;
    const reason = row && typeof row === "object" ? String((row as Record<string, unknown>).reason ?? "") : "";
    if (!applied && reason && reason !== "null") {
      throw new Error(`removeTenantMember.rpc: ${reason}`);
    }

    return;
  }

  await unassignStaffFromClient(params.memberId, safeSlug);
}

// ─── Client Meetings ──────────────────────────────────────────────────────────
export type ClientMeetingMode = "client_meeting" | "check_in_call";

export type ClientMeeting = {
  id: number;
  tenant_slug: string;
  title: string;
  meeting_date: string;
  meeting_mode: ClientMeetingMode;
  meeting_type: string | null;
  notes: string | null;
  status: string;
  created_by_user_id: number | null;
  updated_by_user_id: number | null;
  created_at: string;
  updated_at: string;
};

export type ClientMeetingActionItem = {
  id: number;
  meeting_id: number | null;
  tenant_slug: string;
  title: string;
  details: string | null;
  status: string;
  due_date: string | null;
  assigned_to_user_id: number | null;
  completed_at: string | null;
  sort_order: number;
  created_at: string;
  updated_at: string;
};

export async function listClientMeetings(tenantSlug: string, meetingMode?: ClientMeetingMode): Promise<ClientMeeting[]> {
  const safeSlug = sanitizeTenantSlug(tenantSlug);
  let query = supabase
    .from("client_meetings")
    .select("*")
    .eq("tenant_slug", safeSlug);

  if (meetingMode) {
    query = query.eq("meeting_mode", meetingMode);
  }

  const { data, error } = await query
    .order("meeting_date", { ascending: false })
    .order("created_at", { ascending: false });
  if (error) throw new Error(error.message);
  return (data || []) as ClientMeeting[];
}

export async function getClientMeetingById(tenantSlug: string, meetingId: number, meetingMode?: ClientMeetingMode): Promise<ClientMeeting | null> {
  const safeSlug = sanitizeTenantSlug(tenantSlug);
  let query = supabase
    .from("client_meetings")
    .select("*")
    .eq("tenant_slug", safeSlug)
    .eq("id", meetingId);

  if (meetingMode) {
    query = query.eq("meeting_mode", meetingMode);
  }

  const { data, error } = await query.maybeSingle();
  if (error) throw new Error(error.message);
  return (data as ClientMeeting | null) ?? null;
}

export async function listClientMeetingActionItems(tenantSlug: string, meetingId: number | null): Promise<ClientMeetingActionItem[]> {
  const safeSlug = sanitizeTenantSlug(tenantSlug);
  let query = supabase
    .from("client_meeting_action_items")
    .select("*")
    .eq("tenant_slug", safeSlug);

  if (meetingId == null) {
    query = query.is("meeting_id", null);
  } else {
    query = query.eq("meeting_id", meetingId);
  }

  const { data, error } = await query
    .order("sort_order", { ascending: true })
    .order("created_at", { ascending: true });

  if (error) throw new Error(error.message);
  return (data || []) as ClientMeetingActionItem[];
}

export async function insertClientMeeting(input: {
  tenant_slug: string;
  meeting_mode?: ClientMeetingMode;
  title: string;
  meeting_date: string;
  meeting_type?: string | null;
  notes?: string | null;
  status?: string;
  created_by_user_id?: number | null;
  updated_by_user_id?: number | null;
}): Promise<ClientMeeting> {
  const payload = {
    tenant_slug: sanitizeTenantSlug(input.tenant_slug),
    meeting_mode: input.meeting_mode ?? "client_meeting",
    title: input.title,
    meeting_date: input.meeting_date,
    meeting_type: input.meeting_type ?? null,
    notes: input.notes ?? null,
    status: input.status ?? "completed",
    created_by_user_id: input.created_by_user_id ?? null,
    updated_by_user_id: input.updated_by_user_id ?? null,
  };
  const { data, error } = await supabase.from("client_meetings").insert(payload).select("*").single();
  if (error) throw new Error(error.message);
  return data as ClientMeeting;
}

export async function updateClientMeeting(input: {
  tenant_slug: string;
  id: number;
  meeting_mode?: ClientMeetingMode;
  title: string;
  meeting_date: string;
  meeting_type?: string | null;
  notes?: string | null;
  status?: string;
  updated_by_user_id?: number | null;
}): Promise<ClientMeeting> {
  const payload = {
    title: input.title,
    meeting_date: input.meeting_date,
    meeting_type: input.meeting_type ?? null,
    notes: input.notes ?? null,
    status: input.status ?? "completed",
    updated_by_user_id: input.updated_by_user_id ?? null,
    updated_at: new Date().toISOString(),
  };
  let query = supabase
    .from("client_meetings")
    .update(payload)
    .eq("tenant_slug", sanitizeTenantSlug(input.tenant_slug))
    .eq("id", input.id);

  if (input.meeting_mode) {
    query = query.eq("meeting_mode", input.meeting_mode);
  }

  const { data, error } = await query
    .select("*")
    .single();
  if (error) throw new Error(error.message);
  return data as ClientMeeting;
}

export async function deleteClientMeeting(tenantSlug: string, meetingId: number, meetingMode?: ClientMeetingMode): Promise<void> {
  let query = supabase
    .from("client_meetings")
    .delete()
    .eq("tenant_slug", sanitizeTenantSlug(tenantSlug))
    .eq("id", meetingId);

  if (meetingMode) {
    query = query.eq("meeting_mode", meetingMode);
  }

  const { error } = await query;
  if (error) throw new Error(error.message);
}

export async function replaceClientMeetingActionItems(input: {
  tenant_slug: string;
  meeting_id: number;
  items: Array<{
    title: string;
    details?: string | null;
    status?: string;
    due_date?: string | null;
    assigned_to_user_id?: number | null;
    completed_at?: string | null;
    sort_order?: number;
  }>;
}): Promise<ClientMeetingActionItem[]> {
  const safeSlug = sanitizeTenantSlug(input.tenant_slug);

  const { error: delErr } = await supabase
    .from("client_meeting_action_items")
    .delete()
    .eq("tenant_slug", safeSlug)
    .eq("meeting_id", input.meeting_id);
  if (delErr) throw new Error(delErr.message);

  if (!input.items.length) return [];

  const rows = input.items.map((it, idx) => ({
    meeting_id: input.meeting_id,
    tenant_slug: safeSlug,
    title: it.title,
    details: it.details ?? null,
    status: it.status ?? "open",
    due_date: it.due_date ?? null,
    assigned_to_user_id: it.assigned_to_user_id ?? null,
    completed_at: it.completed_at ?? null,
    sort_order: it.sort_order ?? idx,
  }));

  const { data, error } = await supabase
    .from("client_meeting_action_items")
    .insert(rows)
    .select("*")
    .order("sort_order", { ascending: true });
  if (error) throw new Error(error.message);
  return (data || []) as ClientMeetingActionItem[];
}

export async function listClientActionItemsByTenant(tenantSlug: string, includeCompleted = false): Promise<ClientMeetingActionItem[]> {
  const safeSlug = sanitizeTenantSlug(tenantSlug);
  let query = supabase
    .from("client_meeting_action_items")
    .select("*")
    .eq("tenant_slug", safeSlug);

  if (!includeCompleted) {
    query = query.neq("status", "completed");
  }

  const { data, error } = await query
    .order("meeting_id", { ascending: true })
    .order("sort_order", { ascending: true })
    .order("created_at", { ascending: true });

  if (error) throw new Error(error.message);
  return (data || []) as ClientMeetingActionItem[];
}

export async function insertClientMeetingActionItem(input: {
  tenant_slug: string;
  meeting_id: number | null;
  title: string;
  details?: string | null;
  status?: string;
  due_date?: string | null;
  assigned_to_user_id?: number | null;
  completed_at?: string | null;
  sort_order?: number;
}): Promise<ClientMeetingActionItem> {
  const safeSlug = sanitizeTenantSlug(input.tenant_slug);

  const payload = {
    tenant_slug: safeSlug,
    meeting_id: input.meeting_id ?? null,
    title: input.title,
    details: input.details ?? null,
    status: input.status ?? "open",
    due_date: input.due_date ?? null,
    assigned_to_user_id: input.assigned_to_user_id ?? null,
    completed_at: input.completed_at ?? null,
    sort_order: input.sort_order ?? 0,
  };

  const { data, error } = await supabase
    .from("client_meeting_action_items")
    .insert(payload)
    .select("*")
    .single();

  if (error) throw new Error(error.message);
  return data as ClientMeetingActionItem;
}

export async function deleteClientActionItem(input: { tenant_slug: string; id: number }): Promise<void> {
  const { error } = await supabase
    .from("client_meeting_action_items")
    .delete()
    .eq("tenant_slug", sanitizeTenantSlug(input.tenant_slug))
    .eq("id", input.id);

  if (error) throw new Error(error.message);
}

export async function updateClientMeetingActionItemStatus(input: {
  tenant_slug: string;
  id: number;
  status: string;
}): Promise<ClientMeetingActionItem> {
  const completedAt = input.status === "completed" ? new Date().toISOString() : null;
  const { data, error } = await supabase
    .from("client_meeting_action_items")
    .update({ status: input.status, completed_at: completedAt, updated_at: new Date().toISOString() })
    .eq("tenant_slug", sanitizeTenantSlug(input.tenant_slug))
    .eq("id", input.id)
    .select("*")
    .single();
  if (error) throw new Error(error.message);
  return data as ClientMeetingActionItem;
}

export type CfoTriggerSnapshot = {
  id: string;
  tenant_slug: string;
  period_year: number;
  period_month: number;
  report_month_label: string | null;
  trigger_engine_version: string;
  source_import_id: string | null;
  source_document_id: string | null;
  snapshot_source: "financial_pdf" | "operational";
  metrics_used: Record<string, unknown>;
  trigger_summary: Record<string, unknown>;
  triggered_keys: string[];
  clear_keys: string[];
  unknown_keys: string[];
  triggers: Array<Record<string, unknown>>;
  raw_payload: Record<string, unknown>;
  received_at: string;
  created_at: string;
  updated_at: string;
};

export async function upsertCfoTriggerSnapshot(input: {
  tenant_slug: string;
  period_year: number;
  period_month: number;
  report_month_label?: string | null;
  trigger_engine_version: string;
  source_import_id?: string | null;
  source_document_id?: string | null;
  snapshot_source?: "financial_pdf" | "operational";
  metrics_used?: Record<string, unknown>;
  trigger_summary?: Record<string, unknown>;
  triggered_keys?: string[];
  clear_keys?: string[];
  unknown_keys?: string[];
  triggers?: Array<Record<string, unknown>>;
  raw_payload: Record<string, unknown>;
  received_at?: string;
}): Promise<CfoTriggerSnapshot> {
  const safeSlug = sanitizeTenantSlug(input.tenant_slug);
  const snapshotSource = input.snapshot_source ?? "financial_pdf";
  const receivedAt = input.received_at ?? new Date().toISOString();

  let existing: { id: string } | null = null;

  if (input.source_import_id) {
    const { data, error } = await supabase
      .from("cfo_trigger_snapshots")
      .select("id")
      .eq("source_import_id", input.source_import_id)
      .eq("trigger_engine_version", input.trigger_engine_version)
      .eq("snapshot_source", snapshotSource)
      .maybeSingle();
    if (error) throw new Error(error.message);
    existing = (data as { id: string } | null) ?? null;
  } else {
    const { data, error } = await supabase
      .from("cfo_trigger_snapshots")
      .select("id")
      .eq("tenant_slug", safeSlug)
      .eq("period_year", input.period_year)
      .eq("period_month", input.period_month)
      .eq("trigger_engine_version", input.trigger_engine_version)
      .eq("snapshot_source", snapshotSource)
      .is("source_import_id", null)
      .maybeSingle();
    if (error) throw new Error(error.message);
    existing = (data as { id: string } | null) ?? null;
  }

  const payload = {
    tenant_slug: safeSlug,
    period_year: input.period_year,
    period_month: input.period_month,
    report_month_label: input.report_month_label ?? null,
    trigger_engine_version: input.trigger_engine_version,
    source_import_id: input.source_import_id ?? null,
    source_document_id: input.source_document_id ?? null,
    snapshot_source: snapshotSource,
    metrics_used: input.metrics_used ?? {},
    trigger_summary: input.trigger_summary ?? {},
    triggered_keys: input.triggered_keys ?? [],
    clear_keys: input.clear_keys ?? [],
    unknown_keys: input.unknown_keys ?? [],
    triggers: input.triggers ?? [],
    raw_payload: input.raw_payload,
    received_at: receivedAt,
    updated_at: new Date().toISOString(),
  };

  if (existing?.id) {
    const { data, error } = await supabase
      .from("cfo_trigger_snapshots")
      .update(payload)
      .eq("id", existing.id)
      .select("*")
      .single();
    if (error || !data) throw new Error(error?.message || "Failed to update CFO trigger snapshot");
    return data as CfoTriggerSnapshot;
  }

  const { data, error } = await supabase
    .from("cfo_trigger_snapshots")
    .insert(payload)
    .select("*")
    .single();
  if (error || !data) throw new Error(error?.message || "Failed to insert CFO trigger snapshot");
  return data as CfoTriggerSnapshot;
}

export async function getLatestCfoTriggerSnapshot(
  tenantSlug: string,
  snapshotSource: "financial_pdf" | "operational" = "financial_pdf",
): Promise<CfoTriggerSnapshot | null> {
  const safeSlug = sanitizeTenantSlug(tenantSlug);
  const { data, error } = await supabase
    .from("cfo_trigger_snapshots")
    .select("*")
    .eq("tenant_slug", safeSlug)
    .eq("snapshot_source", snapshotSource)
    .order("period_year", { ascending: false })
    .order("period_month", { ascending: false })
    .order("received_at", { ascending: false })
    .limit(1)
    .maybeSingle();
  if (error) throw new Error(error.message);
  return (data as CfoTriggerSnapshot | null) ?? null;
}

export type CfoTriggerSnapshotPeriod = {
  period_year: number;
  period_month: number;
  report_month_label: string | null;
  trigger_engine_version: string;
  received_at: string;
  triggered_count: number;
  clear_count: number;
  unknown_count: number;
};

export async function listCfoTriggerSnapshotPeriods(
  tenantSlug: string,
  snapshotSource: "financial_pdf" | "operational" = "financial_pdf",
): Promise<CfoTriggerSnapshotPeriod[]> {
  const safeSlug = sanitizeTenantSlug(tenantSlug);
  const { data, error } = await supabase
    .from("cfo_trigger_snapshots")
    .select("period_year, period_month, report_month_label, trigger_engine_version, received_at, trigger_summary, triggered_keys, clear_keys, unknown_keys")
    .eq("tenant_slug", safeSlug)
    .eq("snapshot_source", snapshotSource)
    .order("period_year", { ascending: true })
    .order("period_month", { ascending: true })
    .order("received_at", { ascending: false });
  if (error) throw new Error(error.message);

  const perMonth = new Map<string, CfoTriggerSnapshotPeriod>();

  for (const row of (data || []) as Array<Record<string, unknown>>) {
    const year = Number(row.period_year || 0);
    const month = Number(row.period_month || 0);
    if (!Number.isFinite(year) || !Number.isFinite(month) || month < 1 || month > 12) continue;
    const key = `${year}-${month}`;
    if (perMonth.has(key)) continue;

    const summary = row.trigger_summary && typeof row.trigger_summary === "object"
      ? (row.trigger_summary as Record<string, unknown>)
      : {};

    const triggeredKeys = Array.isArray(row.triggered_keys) ? row.triggered_keys : [];
    const clearKeys = Array.isArray(row.clear_keys) ? row.clear_keys : [];
    const unknownKeys = Array.isArray(row.unknown_keys) ? row.unknown_keys : [];

    const triggeredCountRaw = Number(summary.triggered);
    const clearCountRaw = Number(summary.clear);
    const unknownCountRaw = Number(summary.unknown);

    perMonth.set(key, {
      period_year: year,
      period_month: month,
      report_month_label: row.report_month_label == null ? null : String(row.report_month_label),
      trigger_engine_version: String(row.trigger_engine_version || ""),
      received_at: String(row.received_at || ""),
      triggered_count: Number.isFinite(triggeredCountRaw) ? triggeredCountRaw : triggeredKeys.length,
      clear_count: Number.isFinite(clearCountRaw) ? clearCountRaw : clearKeys.length,
      unknown_count: Number.isFinite(unknownCountRaw) ? unknownCountRaw : unknownKeys.length,
    });
  }

  return Array.from(perMonth.values()).sort((a, b) => {
    if (a.period_year !== b.period_year) return a.period_year - b.period_year;
    return a.period_month - b.period_month;
  });
}

export async function getCfoTriggerSnapshotByPeriod(
  tenantSlug: string,
  periodYear: number,
  periodMonth: number,
  snapshotSource: "financial_pdf" | "operational" = "financial_pdf",
): Promise<CfoTriggerSnapshot | null> {
  const safeSlug = sanitizeTenantSlug(tenantSlug);
  const { data, error } = await supabase
    .from("cfo_trigger_snapshots")
    .select("*")
    .eq("tenant_slug", safeSlug)
    .eq("snapshot_source", snapshotSource)
    .eq("period_year", periodYear)
    .eq("period_month", periodMonth)
    .order("received_at", { ascending: false })
    .order("updated_at", { ascending: false })
    .limit(1)
    .maybeSingle();
  if (error) throw new Error(error.message);
  return (data as CfoTriggerSnapshot | null) ?? null;
}

export async function deleteCfoTriggerSnapshotPeriod(
  tenantSlug: string,
  periodYear: number,
  periodMonth: number,
  snapshotSource: "financial_pdf" | "operational" = "financial_pdf",
): Promise<number> {
  const safeSlug = sanitizeTenantSlug(tenantSlug);

  const { data, error } = await supabase
    .from("cfo_trigger_snapshots")
    .delete()
    .eq("tenant_slug", safeSlug)
    .eq("snapshot_source", snapshotSource)
    .eq("period_year", periodYear)
    .eq("period_month", periodMonth)
    .select("id");

  if (error) throw new Error(error.message);
  return Array.isArray(data) ? data.length : 0;
}

export type CoachingPriority = {
  id: string;
  tenant_slug: string;
  year: number;
  title: string;
  completed: boolean;
  sort_order: number;
  created_by_user_id: number | null;
  completed_at: string | null;
  created_at: string;
  updated_at: string;
};

export async function listCoachingPriorities(tenantSlug: string, year: number): Promise<CoachingPriority[]> {
  const safeSlug = sanitizeTenantSlug(tenantSlug);
  const { data, error } = await supabase
    .from("coaching_priorities")
    .select("*")
    .eq("tenant_slug", safeSlug)
    .eq("year", year)
    .order("completed", { ascending: true })
    .order("sort_order", { ascending: true })
    .order("created_at", { ascending: true });
  if (error) throw new Error(error.message);
  return (data || []) as CoachingPriority[];
}

export async function createCoachingPriority(input: {
  tenant_slug: string;
  year: number;
  title: string;
  created_by_user_id?: number | null;
  sort_order?: number;
}): Promise<CoachingPriority> {
  const safeSlug = sanitizeTenantSlug(input.tenant_slug);
  const payload = {
    tenant_slug: safeSlug,
    year: input.year,
    title: input.title.trim(),
    completed: false,
    sort_order: input.sort_order ?? 0,
    created_by_user_id: input.created_by_user_id ?? null,
  };
  const { data, error } = await supabase
    .from("coaching_priorities")
    .insert(payload)
    .select("*")
    .single();
  if (error || !data) throw new Error(error?.message || "Failed to create coaching priority");
  return data as CoachingPriority;
}

export async function updateCoachingPriorityCompletion(input: {
  tenant_slug: string;
  id: string;
  completed: boolean;
}): Promise<CoachingPriority> {
  const safeSlug = sanitizeTenantSlug(input.tenant_slug);
  const completedAt = input.completed ? new Date().toISOString() : null;
  const { data, error } = await supabase
    .from("coaching_priorities")
    .update({ completed: input.completed, completed_at: completedAt, updated_at: new Date().toISOString() })
    .eq("tenant_slug", safeSlug)
    .eq("id", input.id)
    .select("*")
    .single();
  if (error || !data) throw new Error(error?.message || "Failed to update coaching priority");
  return data as CoachingPriority;
}

export async function updateCoachingPriorityTitle(input: {
  tenant_slug: string;
  id: string;
  title: string;
}): Promise<CoachingPriority> {
  const safeSlug = sanitizeTenantSlug(input.tenant_slug);
  const title = String(input.title || "").trim();
  if (!title) throw new Error("Priority title is required.");

  const { data, error } = await supabase
    .from("coaching_priorities")
    .update({ title, updated_at: new Date().toISOString() })
    .eq("tenant_slug", safeSlug)
    .eq("id", input.id)
    .select("*")
    .single();

  if (error || !data) throw new Error(error?.message || "Failed to update coaching priority title");
  return data as CoachingPriority;
}

export async function deleteCoachingPriority(tenantSlug: string, id: string): Promise<void> {
  const safeSlug = sanitizeTenantSlug(tenantSlug);
  const { error } = await supabase
    .from("coaching_priorities")
    .delete()
    .eq("tenant_slug", safeSlug)
    .eq("id", id);
  if (error) throw new Error(error.message);
}

export async function reorderCoachingPriorities(input: {
  tenant_slug: string;
  year: number;
  item_ids: string[];
}): Promise<void> {
  const safeSlug = sanitizeTenantSlug(input.tenant_slug);
  const updates = input.item_ids.map((id, index) =>
    supabase
      .from("coaching_priorities")
      .update({ sort_order: index, updated_at: new Date().toISOString() })
      .eq("tenant_slug", safeSlug)
      .eq("year", input.year)
      .eq("id", id)
  );
  const results = await Promise.all(updates);
  const failure = results.find((r) => !!r.error);
  if (failure?.error) throw new Error(failure.error.message);
}

export type WorkspaceNoteCategory =
  | "general"
  | "bookkeeping"
  | "tax"
  | "payroll"
  | "urgent"
  | "follow_up";

export type WorkspaceNote = {
  id: string;
  tenant_slug: string;
  organization_id: string | null;
  title: string;
  content: string;
  category: WorkspaceNoteCategory;
  is_pinned: boolean;
  is_archived: boolean;
  created_by_user_id: string;
  updated_by_user_id: string | null;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
};

export async function listWorkspaceNotes(input: {
  tenant_slug: string;
  q?: string;
  category?: WorkspaceNoteCategory;
  pinnedOnly?: boolean;
  includeArchived?: boolean;
  sortBy?: "created_at" | "updated_at" | "title";
  sortDir?: "asc" | "desc";
  limit?: number;
}): Promise<WorkspaceNote[]> {
  const safeSlug = sanitizeTenantSlug(input.tenant_slug);
  const sortBy = input.sortBy ?? "updated_at";
  const ascending = (input.sortDir ?? "desc") === "asc";
  const limit = input.limit ?? 25;

  let query = supabase
    .from("workspace_notes")
    .select("*")
    .eq("tenant_slug", safeSlug)
    .is("deleted_at", null)
    .order(sortBy, { ascending })
    .limit(limit);

  if (!input.includeArchived) query = query.eq("is_archived", false);
  if (input.pinnedOnly) query = query.eq("is_pinned", true);
  if (input.category) query = query.eq("category", input.category);
  if (input.q && input.q.trim()) {
    const q = input.q.trim();
    query = query.or(`title.ilike.%${q}%,content.ilike.%${q}%`);
  }

  const { data, error } = await query;
  if (error) throw new Error(error.message);
  return (data || []) as WorkspaceNote[];
}

export async function getWorkspaceNoteById(input: {
  noteId: string;
  tenant_slug: string;
}): Promise<WorkspaceNote | null> {
  const { data, error } = await supabase
    .from("workspace_notes")
    .select("*")
    .eq("id", input.noteId)
    .eq("tenant_slug", sanitizeTenantSlug(input.tenant_slug))
    .is("deleted_at", null)
    .maybeSingle();
  if (error) throw new Error(error.message);
  return (data as WorkspaceNote | null) ?? null;
}

export async function createWorkspaceNote(input: {
  tenant_slug: string;
  organization_id?: string | null;
  title: string;
  content: string;
  category?: WorkspaceNoteCategory;
  created_by_user_id: string;
}): Promise<WorkspaceNote> {
  const payload = {
    tenant_slug: sanitizeTenantSlug(input.tenant_slug),
    organization_id: input.organization_id ?? null,
    title: input.title,
    content: input.content,
    category: input.category ?? "general",
    created_by_user_id: input.created_by_user_id,
    updated_by_user_id: input.created_by_user_id,
  };
  const { data, error } = await supabase.from("workspace_notes").insert(payload).select("*").single();
  if (error) throw new Error(error.message);
  return data as WorkspaceNote;
}

export async function updateWorkspaceNote(input: {
  noteId: string;
  tenant_slug: string;
  title?: string;
  content?: string;
  category?: WorkspaceNoteCategory;
  updated_by_user_id: string;
}): Promise<WorkspaceNote> {
  const patch: Record<string, any> = {
    updated_by_user_id: input.updated_by_user_id,
    updated_at: new Date().toISOString(),
  };
  if (input.title !== undefined) patch.title = input.title;
  if (input.content !== undefined) patch.content = input.content;
  if (input.category !== undefined) patch.category = input.category;

  const { data, error } = await supabase
    .from("workspace_notes")
    .update(patch)
    .eq("id", input.noteId)
    .eq("tenant_slug", sanitizeTenantSlug(input.tenant_slug))
    .is("deleted_at", null)
    .select("*")
    .single();
  if (error) throw new Error(error.message);
  return data as WorkspaceNote;
}

export async function setWorkspaceNotePinned(input: {
  noteId: string;
  tenant_slug: string;
  isPinned: boolean;
  updated_by_user_id: string;
}): Promise<WorkspaceNote> {
  const { data, error } = await supabase
    .from("workspace_notes")
    .update({
      is_pinned: input.isPinned,
      updated_by_user_id: input.updated_by_user_id,
      updated_at: new Date().toISOString(),
    })
    .eq("id", input.noteId)
    .eq("tenant_slug", sanitizeTenantSlug(input.tenant_slug))
    .is("deleted_at", null)
    .select("*")
    .single();
  if (error) throw new Error(error.message);
  return data as WorkspaceNote;
}

export async function setWorkspaceNoteArchived(input: {
  noteId: string;
  tenant_slug: string;
  isArchived: boolean;
  updated_by_user_id: string;
}): Promise<WorkspaceNote> {
  const { data, error } = await supabase
    .from("workspace_notes")
    .update({
      is_archived: input.isArchived,
      updated_by_user_id: input.updated_by_user_id,
      updated_at: new Date().toISOString(),
    })
    .eq("id", input.noteId)
    .eq("tenant_slug", sanitizeTenantSlug(input.tenant_slug))
    .is("deleted_at", null)
    .select("*")
    .single();
  if (error) throw new Error(error.message);
  return data as WorkspaceNote;
}

export async function softDeleteWorkspaceNote(input: {
  noteId: string;
  tenant_slug: string;
  updated_by_user_id: string;
}): Promise<void> {
  const { error } = await supabase
    .from("workspace_notes")
    .update({
      deleted_at: new Date().toISOString(),
      updated_by_user_id: input.updated_by_user_id,
      updated_at: new Date().toISOString(),
    })
    .eq("id", input.noteId)
    .eq("tenant_slug", sanitizeTenantSlug(input.tenant_slug))
    .is("deleted_at", null);
  if (error) throw new Error(error.message);
}

export type WorkspaceNoteComment = {
  id: string;
  note_id: string;
  tenant_slug: string;
  content: string;
  created_by_user_id: string;
  updated_by_user_id: string | null;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
};

export type ClientWorkspaceAccess = {
  id: string;
  portal_user_id: number;
  tenant_slug: string;
  access_type: "owner" | "member";
  is_primary: boolean;
  access_grant_source?: TenantAccessGrantSource | null;
  created_at: string;
  updated_at: string;
  deleted_at: string | null;
};

export type PortalInviteRow = {
  invite_token: string;
  email: string;
  tenant_slug: string;
  status: string;
  expires_at: string | null;
  revoked_at: string | null;
  supabase_link?: string | null;
  used_at?: string | null;
  created_at?: string | null;
  updated_at?: string | null;
  accepted_at?: string | null;
};

export async function listWorkspaceNoteComments(input: {
  note_id: string;
  tenant_slug: string;
}): Promise<WorkspaceNoteComment[]> {
  const { data, error } = await supabase
    .from("workspace_note_comments")
    .select("*")
    .eq("note_id", input.note_id)
    .eq("tenant_slug", sanitizeTenantSlug(input.tenant_slug))
    .is("deleted_at", null)
    .order("created_at", { ascending: true });
  if (error) throw new Error(error.message);
  return (data || []) as WorkspaceNoteComment[];
}

export async function getWorkspaceNoteCommentById(input: {
  comment_id: string;
  tenant_slug: string;
}): Promise<WorkspaceNoteComment | null> {
  const { data, error } = await supabase
    .from("workspace_note_comments")
    .select("*")
    .eq("id", input.comment_id)
    .eq("tenant_slug", sanitizeTenantSlug(input.tenant_slug))
    .is("deleted_at", null)
    .maybeSingle();
  if (error) throw new Error(error.message);
  return (data as WorkspaceNoteComment | null) ?? null;
}

export async function createWorkspaceNoteComment(input: {
  note_id: string;
  tenant_slug: string;
  content: string;
  created_by_user_id: string;
}): Promise<WorkspaceNoteComment> {
  const { data, error } = await supabase
    .from("workspace_note_comments")
    .insert({
      note_id: input.note_id,
      tenant_slug: sanitizeTenantSlug(input.tenant_slug),
      content: input.content,
      created_by_user_id: input.created_by_user_id,
      updated_by_user_id: input.created_by_user_id,
    })
    .select("*")
    .single();
  if (error) throw new Error(error.message);
  return data as WorkspaceNoteComment;
}

export async function updateWorkspaceNoteComment(input: {
  comment_id: string;
  tenant_slug: string;
  content: string;
  updated_by_user_id: string;
}): Promise<WorkspaceNoteComment> {
  const { data, error } = await supabase
    .from("workspace_note_comments")
    .update({
      content: input.content,
      updated_by_user_id: input.updated_by_user_id,
      updated_at: new Date().toISOString(),
    })
    .eq("id", input.comment_id)
    .eq("tenant_slug", sanitizeTenantSlug(input.tenant_slug))
    .is("deleted_at", null)
    .select("*")
    .single();
  if (error) throw new Error(error.message);
  return data as WorkspaceNoteComment;
}

export async function softDeleteWorkspaceNoteComment(input: {
  comment_id: string;
  tenant_slug: string;
  updated_by_user_id: string;
}): Promise<void> {
  const { error } = await supabase
    .from("workspace_note_comments")
    .update({
      deleted_at: new Date().toISOString(),
      updated_by_user_id: input.updated_by_user_id,
      updated_at: new Date().toISOString(),
    })
    .eq("id", input.comment_id)
    .eq("tenant_slug", sanitizeTenantSlug(input.tenant_slug))
    .is("deleted_at", null);
  if (error) throw new Error(error.message);
}

export async function countWorkspaceNoteCommentsByNoteIds(input: {
  tenant_slug: string;
  noteIds: string[];
}): Promise<Record<string, number>> {
  const noteIds = input.noteIds.filter(Boolean);
  if (noteIds.length === 0) return {};

  const { data, error } = await supabase
    .from("workspace_note_comments")
    .select("note_id")
    .eq("tenant_slug", sanitizeTenantSlug(input.tenant_slug))
    .in("note_id", noteIds)
    .is("deleted_at", null);
  if (error) throw new Error(error.message);

  const counts: Record<string, number> = {};
  for (const row of (data ?? []) as Array<{ note_id: string }>) {
    counts[row.note_id] = (counts[row.note_id] ?? 0) + 1;
  }
  return counts;
}

export async function listClientWorkspaceAccessByUserId(portalUserId: number): Promise<ClientWorkspaceAccess[]> {
  const { data, error } = await supabase
    .from("client_workspace_access")
    .select("*")
    .eq("portal_user_id", portalUserId)
    .is("deleted_at", null)
    .order("is_primary", { ascending: false })
    .order("updated_at", { ascending: false });

  if (error) throw new Error(`listClientWorkspaceAccessByUserId: ${error.message}`);
  return (data ?? []) as ClientWorkspaceAccess[];
}

export async function hasRevokedClientWorkspaceAccessByUserAndTenant(
  portalUserId: number,
  tenantSlug: string,
): Promise<boolean> {
  const safeSlug = sanitizeTenantSlug(tenantSlug);
  if (!safeSlug) return false;

  const { data, error } = await supabase
    .from("client_workspace_access")
    .select("id")
    .eq("portal_user_id", portalUserId)
    .eq("tenant_slug", safeSlug)
    .not("deleted_at", "is", null)
    .limit(1)
    .maybeSingle();

  if (error) throw new Error(`hasRevokedClientWorkspaceAccessByUserAndTenant: ${error.message}`);
  return Boolean(data);
}

export async function listPortalTenantsBySlugs(slugs: string[]): Promise<PortalTenant[]> {
  const cleaned = Array.from(new Set(slugs.map((s) => sanitizeTenantSlug(s)).filter(Boolean)));
  if (!cleaned.length) return [];

  const { data, error } = await supabase
    .from("portal_tenants")
    .select("*")
    .in("slug", cleaned);

  if (error) throw new Error(`listPortalTenantsBySlugs: ${error.message}`);
  return (data ?? []) as PortalTenant[];
}

export async function getClientWorkspaceAccessByUserAndTenant(
  portalUserId: number,
  tenantSlug: string,
): Promise<ClientWorkspaceAccess | null> {
  const { data, error } = await supabase
    .from("client_workspace_access")
    .select("*")
    .eq("portal_user_id", portalUserId)
    .eq("tenant_slug", tenantSlug)
    .is("deleted_at", null)
    .maybeSingle();

  if (error) throw new Error(`getClientWorkspaceAccessByUserAndTenant: ${error.message}`);
  return (data ?? null) as ClientWorkspaceAccess | null;
}

export async function upsertClientWorkspaceAccess(input: {
  portal_user_id: number;
  tenant_slug: string;
  access_type?: "owner" | "member";
  is_primary?: boolean;
  access_grant_source?: TenantAccessGrantSource;
}): Promise<ClientWorkspaceAccess> {
  const safeSlug = sanitizeTenantSlug(input.tenant_slug);

  const { data: existingAny, error: existingAnyErr } = await supabase
    .from("client_workspace_access")
    .select("*")
    .eq("portal_user_id", input.portal_user_id)
    .eq("tenant_slug", safeSlug)
    .maybeSingle();

  if (existingAnyErr) throw new Error(`upsertClientWorkspaceAccess(existing): ${existingAnyErr.message}`);

  if (existingAny) {
    const patch: Record<string, unknown> = {
      access_type: input.access_type ?? (existingAny as any).access_type,
      deleted_at: null,
      updated_at: new Date().toISOString(),
    };

    if (input.access_grant_source) {
      const existingSource = (existingAny as any).access_grant_source as TenantAccessGrantSource | null | undefined;
      const existingType = (existingAny as any).access_type as "owner" | "member" | undefined;
      if (existingType !== "owner" && existingSource !== "invite_accepted") {
        patch.access_grant_source = input.access_grant_source;
      }
    }

    if (input.is_primary === true) patch.is_primary = true;

    const { data, error } = await supabase
      .from("client_workspace_access")
      .update(patch)
      .eq("id", (existingAny as any).id)
      .select("*")
      .single();
    if (error) throw new Error(`upsertClientWorkspaceAccess(update): ${error.message}`);
    return data as ClientWorkspaceAccess;
  }

  const payload = {
    portal_user_id: input.portal_user_id,
    tenant_slug: safeSlug,
    access_type: input.access_type ?? "owner",
    is_primary: input.is_primary ?? false,
    access_grant_source: input.access_grant_source ?? "legacy",
  };

  const { data, error } = await supabase
    .from("client_workspace_access")
    .insert(payload)
    .select("*")
    .single();

  if (error) throw new Error(`upsertClientWorkspaceAccess(insert): ${error.message}`);
  return data as ClientWorkspaceAccess;
}

export async function revokeClientWorkspaceAccess(input: {
  portal_user_id: number;
  tenant_slug: string;
}): Promise<void> {
  const safeSlug = sanitizeTenantSlug(input.tenant_slug);

  const { error } = await supabase
    .from("client_workspace_access")
    .update({
      deleted_at: new Date().toISOString(),
      is_primary: false,
      updated_at: new Date().toISOString(),
    })
    .eq("portal_user_id", input.portal_user_id)
    .eq("tenant_slug", safeSlug)
    .is("deleted_at", null);

  if (error) throw new Error(`revokeClientWorkspaceAccess: ${error.message}`);
}

export async function ensureClientPrimaryWorkspace(portalUserId: number): Promise<void> {
  const rows = await listClientWorkspaceAccessByUserId(portalUserId);
  if (!rows.length) return;

  const hasPrimary = rows.some((r) => r.is_primary);
  if (hasPrimary) return;

  const fallback = rows[0];
  const { error } = await supabase
    .from("client_workspace_access")
    .update({ is_primary: true, updated_at: new Date().toISOString() })
    .eq("id", fallback.id)
    .is("deleted_at", null);

  if (error) throw new Error(`ensureClientPrimaryWorkspace: ${error.message}`);
}

export async function getLatestInviteForEmailAndTenant(email: string, tenantSlug: string): Promise<PortalInviteRow | null> {
  const normalizedEmail = String(email || "").trim().toLowerCase();
  const safeSlug = sanitizeTenantSlug(tenantSlug);
  if (!normalizedEmail || !safeSlug) return null;

  const { data, error } = await supabase
    .from("portal_invites")
    .select("invite_token,email,tenant_slug,status,expires_at,revoked_at,used_at,created_at,updated_at,accepted_at")
    .eq("email", normalizedEmail)
    .eq("tenant_slug", safeSlug)
    .order("created_at", { ascending: false })
    .limit(1)
    .maybeSingle();

  if (error) {
    const fallback = await supabase
      .from("portal_invites")
      .select("invite_token,email,tenant_slug,status,expires_at,revoked_at,created_at,updated_at")
      .eq("email", normalizedEmail)
      .eq("tenant_slug", safeSlug)
      .order("created_at", { ascending: false })
      .limit(1)
      .maybeSingle();

    if (fallback.error) throw new Error(`getLatestInviteForEmailAndTenant: ${fallback.error.message}`);
    return (fallback.data ?? null) as PortalInviteRow | null;
  }

  return (data ?? null) as PortalInviteRow | null;
}

export async function getInviteByToken(inviteToken: string): Promise<PortalInviteRow | null> {
  const token = String(inviteToken || "").trim();
  if (!token) return null;

  const { data, error } = await supabase
    .from("portal_invites")
    .select("invite_token,email,tenant_slug,status,expires_at,revoked_at,used_at,created_at,updated_at,accepted_at")
    .eq("invite_token", token)
    .maybeSingle();

  if (error) {
    const fallback = await supabase
      .from("portal_invites")
      .select("invite_token,email,tenant_slug,status,expires_at,revoked_at,created_at,updated_at")
      .eq("invite_token", token)
      .maybeSingle();

    if (fallback.error) throw new Error(`getInviteByToken: ${fallback.error.message}`);
    return (fallback.data ?? null) as PortalInviteRow | null;
  }

  return (data ?? null) as PortalInviteRow | null;
}

export async function markInviteAcceptedByToken(inviteToken: string): Promise<void> {
  const token = String(inviteToken || "").trim();
  if (!token) return;

  const nowIso = new Date().toISOString();

  // Preferred status for accepted invites in current DB constraint is "used".
  const primary = await supabase
    .from("portal_invites")
    .update({ status: "used", used_at: nowIso, accepted_at: nowIso, updated_at: nowIso })
    .eq("invite_token", token)
    .eq("invite_type", "client")
    .is("service_type", null)
    .is("intended_portal_user_id", null)
    .eq("status", "pending")
    .is("revoked_at", null);

  if (!primary.error) return;

  const msg = String(primary.error.message || "").toLowerCase();

  // Backward compatibility for schemas without used_at / accepted_at columns.
  if (msg.includes("used_at") || msg.includes("accepted_at")) {
    const fallback = await supabase
      .from("portal_invites")
      .update({ status: "used", updated_at: nowIso })
      .eq("invite_token", token)
      .eq("invite_type", "client")
      .is("service_type", null)
      .is("intended_portal_user_id", null)
      .eq("status", "pending")
      .is("revoked_at", null);

    if (!fallback.error) return;
  }

  throw new Error(`markInviteAcceptedByToken: ${primary.error.message}`);
}

export type AcceptInviteAtomicResult = {
  applied: boolean;
  tenant_slug: string | null;
  reason: string | null;
};

export type GrantWorkspaceAccessAdminAtomicResult = {
  applied: boolean;
  reason: string | null;
};

export async function acceptInviteForPortalUserAtomic(input: {
  inviteToken: string;
  portalUserId: number;
  userEmail: string;
}): Promise<{ applied: boolean; tenantSlug: string | null; reason: string | null }> {
  const inviteToken = String(input.inviteToken || "").trim();
  const userEmail = String(input.userEmail || "").trim().toLowerCase();

  if (!inviteToken || !userEmail || !isSafeIntegerId(input.portalUserId)) {
    return { applied: false, tenantSlug: null, reason: "invalid_input" };
  }

  const { data, error } = await supabase.rpc("accept_portal_invite_atomic", {
    p_invite_token: inviteToken,
    p_portal_user_id: input.portalUserId,
    p_user_email: userEmail,
  });

  if (error) {
    throw new Error(`acceptInviteForPortalUserAtomic.rpc: ${error.message}`);
  }

  const row = Array.isArray(data) ? (data[0] as AcceptInviteAtomicResult | undefined) : (data as AcceptInviteAtomicResult | null);
  if (!row) {
    return { applied: false, tenantSlug: null, reason: "empty_result" };
  }

  return {
    applied: Boolean(row.applied),
    tenantSlug: row.tenant_slug ? String(row.tenant_slug) : null,
    reason: row.reason ? String(row.reason) : null,
  };
}

export async function grantClientWorkspaceAccessAdminAtomic(input: {
  portalUserId: number;
  tenantSlug: string;
}): Promise<{ applied: boolean; reason: string | null }> {
  const portalUserId = Number(input.portalUserId ?? 0);
  const tenantSlug = sanitizeTenantSlug(input.tenantSlug);

  if (!portalUserId || !tenantSlug) {
    return { applied: false, reason: "invalid_input" };
  }

  const { data, error } = await supabase.rpc("grant_client_workspace_access_admin_atomic", {
    p_portal_user_id: portalUserId,
    p_tenant_slug: tenantSlug,
  });

  if (error) {
    throw new Error(`grantClientWorkspaceAccessAdminAtomic.rpc: ${error.message}`);
  }

  const row = Array.isArray(data)
    ? (data[0] as GrantWorkspaceAccessAdminAtomicResult | undefined)
    : (data as GrantWorkspaceAccessAdminAtomicResult | null);

  if (!row) {
    return { applied: false, reason: "empty_result" };
  }

  return {
    applied: Boolean(row.applied),
    reason: row.reason ? String(row.reason) : null,
  };
}

export async function revokeOtherPendingInvitesForEmailAndTenant(input: {
  email: string;
  tenantSlug: string;
  keepInviteToken: string;
}): Promise<void> {
  const email = String(input.email || "").trim().toLowerCase();
  const tenantSlug = sanitizeTenantSlug(input.tenantSlug);
  const keepInviteToken = String(input.keepInviteToken || "").trim();
  if (!email || !tenantSlug || !keepInviteToken) return;

  const { error } = await supabase.rpc("revoke_pending_portal_invites_except", {
    p_email: email,
    p_tenant_slug: tenantSlug,
    p_keep_invite_token: keepInviteToken,
  });

  if (error) {
    throw new Error(`revokeOtherPendingInvitesForEmailAndTenant.rpc: ${error.message}`);
  }
}

export async function revokeInviteByToken(inviteToken: string): Promise<void> {
  const token = String(inviteToken || "").trim();
  if (!token) return;

  const nowIso = new Date().toISOString();
  const { error } = await supabase
    .from("portal_invites")
    .update({ status: "revoked", revoked_at: nowIso, updated_at: nowIso })
    .eq("invite_token", token)
    .eq("invite_type", "client")
    .is("service_type", null)
    .is("intended_portal_user_id", null)
    .eq("status", "pending")
    .is("revoked_at", null);

  if (error) {
    const fallback = await supabase
      .from("portal_invites")
      .update({ status: "revoked", revoked_at: nowIso })
      .eq("invite_token", token)
      .eq("invite_type", "client")
      .is("service_type", null)
      .is("intended_portal_user_id", null)
      .eq("status", "pending")
      .is("revoked_at", null);
    if (fallback.error) {
      throw new Error(`revokeInviteByToken: ${fallback.error.message}`);
    }
  }
}

// ─── Service-aware invitation v2 adapter layer (inactive wiring) ─────────────

export type ClientServiceType = "monthly" | "tax";
export type ClientServiceAccessStatus = "pending_setup" | "granted" | "revoked";
export type ServiceAuthorizationExpectedStatus = "missing" | ClientServiceAccessStatus;
export type TenantServiceAssignmentStatus = "active" | "inactive" | "churned";
export type ServiceScopeRevision = string; // decimal BIGINT string
export type DeliveryFailureClassification = "definitive_failure" | "uncertain_delivery";

export type ScopedServiceOperationBlockReason = "service_aware_invitation_orchestration_disabled";

export type ServiceInviteRetryClassification =
  | "token_retry_pending"
  | "token_retry_expired"
  | "token_retry_historical"
  | "token_conflict"
  | "stale_scope_revision"
  | "service_invites_not_activated";

export type AuthorizeClientServiceAccessAdminV2Result = {
  applied: boolean;
  scopeRevision: ServiceScopeRevision | null;
  accessStatus: ClientServiceAccessStatus | null;
  invalidatedInviteCount: number;
  reason: string | null;
};

export type IssueClientServiceInviteAdminV2Result = {
  applied: boolean;
  inviteId: string | null;
  inviteToken: string | null;
  tenantSlug: string | null;
  serviceType: ClientServiceType | null;
  scopeRevision: ServiceScopeRevision | null;
  replacedCount: number;
  actionablePending: boolean;
  reason: string | null;
};

export type AcceptPortalInviteServiceAtomicV2Result = {
  applied: boolean;
  inviteId: string | null;
  tenantSlug: string | null;
  serviceType: ClientServiceType | null;
  scopeRevision: ServiceScopeRevision | null;
  membershipApplied: boolean;
  accessApplied: boolean;
  inviteUsed: boolean;
  reason: string | null;
  currentAccessStatus: ClientServiceAccessStatus | null;
};

export type RevokeClientServiceInviteAdminV2Result = {
  applied: boolean;
  inviteId: string | null;
  tenantSlug: string | null;
  serviceType: ClientServiceType | null;
  scopeRevision: ServiceScopeRevision | null;
  reason: string | null;
};

export type CompensateClientServiceInviteDeliveryFailureV2Result = {
  applied: boolean;
  inviteId: string | null;
  protectedNewerInvite: boolean;
  scopeRevision: ServiceScopeRevision | null;
  reason: string | null;
};

const MAX_SAFE_INTEGER_BIGINT = BigInt(Number.MAX_SAFE_INTEGER);

function isSafeIntegerId(value: unknown): value is number {
  return typeof value === "number" && Number.isInteger(value) && Number.isSafeInteger(value) && value > 0;
}

function throwRpcTransportError(fnName: string, error: unknown): never {
  const code = String((error as { code?: unknown } | null)?.code ?? "").trim();
  const details = String((error as { details?: unknown } | null)?.details ?? "").trim();
  const hint = String((error as { hint?: unknown } | null)?.hint ?? "").trim();

  const suffixParts = [
    code ? `code=${code}` : "",
    details ? "details=present" : "",
    hint ? "hint=present" : "",
  ].filter(Boolean);

  const suffix = suffixParts.length ? ` (${suffixParts.join(", ")})` : "";
  throw new Error(`${fnName}.rpc_failed${suffix}`);
}

function throwQueryTransportError(fnName: string, error: unknown): never {
  const code = String((error as { code?: unknown } | null)?.code ?? "").trim();
  const details = String((error as { details?: unknown } | null)?.details ?? "").trim();
  const hint = String((error as { hint?: unknown } | null)?.hint ?? "").trim();

  const suffixParts = [
    code ? `code=${code}` : "",
    details ? "details=present" : "",
    hint ? "hint=present" : "",
  ].filter(Boolean);

  const suffix = suffixParts.length ? ` (${suffixParts.join(", ")})` : "";
  throw new Error(`${fnName}.query_failed${suffix}`);
}

function toRpcRow(data: unknown, fnName: string): Record<string, unknown> {
  const row = Array.isArray(data) ? data[0] : data;
  if (Array.isArray(data) && data.length !== 1) {
    throw new Error(`${fnName}: expected single-row TABLE result, got ${data.length}`);
  }
  if (!row || typeof row !== "object" || Array.isArray(row)) {
    throw new Error(`${fnName}: malformed RPC response row`);
  }
  return row as Record<string, unknown>;
}

function readBooleanField(row: Record<string, unknown>, key: string, fnName: string): boolean {
  const value = row[key];
  if (typeof value !== "boolean") {
    throw new Error(`${fnName}: malformed boolean field ${key}`);
  }
  return value;
}

function readNullableTextField(row: Record<string, unknown>, key: string, fnName: string): string | null {
  const value = row[key];
  if (value == null) return null;
  if (typeof value !== "string") {
    throw new Error(`${fnName}: malformed text field ${key}`);
  }
  return value;
}

function readNonNegativeIntegerField(row: Record<string, unknown>, key: string, fnName: string): number {
  const value = row[key];
  if (typeof value !== "number" || !Number.isInteger(value) || value < 0 || !Number.isSafeInteger(value)) {
    throw new Error(`${fnName}: malformed integer field ${key}`);
  }
  return value;
}

function readSafeBigintAsNumber(value: unknown, fieldName: string, context: string): number {
  if (typeof value === "number") {
    if (!Number.isInteger(value) || !Number.isSafeInteger(value)) {
      throw new Error(`${context}: ${fieldName} is not a safe integer`);
    }
    return value;
  }

  let parsed: bigint;
  if (typeof value === "bigint") {
    parsed = value;
  } else if (typeof value === "string") {
    const text = value.trim();
    if (!/^-?\d+$/.test(text)) {
      throw new Error(`${context}: malformed bigint field ${fieldName}`);
    }
    parsed = BigInt(text);
  } else {
    throw new Error(`${context}: malformed bigint field ${fieldName}`);
  }

  if (parsed > MAX_SAFE_INTEGER_BIGINT || parsed < -MAX_SAFE_INTEGER_BIGINT) {
    throw new Error(`${context}: ${fieldName} exceeds JavaScript safe integer range`);
  }

  return Number(parsed);
}

function normalizeScopeRevisionInput(value: ServiceScopeRevision | number | bigint | null | undefined, fieldName: string): string | null {
  if (value == null) return null;

  let parsed: bigint;
  if (typeof value === "bigint") {
    parsed = value;
  } else if (typeof value === "number") {
    if (!Number.isInteger(value) || !Number.isSafeInteger(value)) {
      throw new Error(`${fieldName}: expected safe integer revision`);
    }
    parsed = BigInt(value);
  } else {
    const text = String(value).trim();
    if (!/^\d+$/.test(text)) {
      throw new Error(`${fieldName}: expected positive integer revision`);
    }
    parsed = BigInt(text);
  }

  if (parsed < BigInt(1)) {
    throw new Error(`${fieldName}: expected revision >= 1`);
  }

  return parsed.toString();
}

function readNullableScopeRevision(row: Record<string, unknown>, key: string, fnName: string): ServiceScopeRevision | null {
  const value = row[key];
  if (value == null) return null;

  let parsed: bigint;
  if (typeof value === "bigint") {
    parsed = value;
  } else if (typeof value === "number") {
    if (!Number.isInteger(value) || !Number.isSafeInteger(value)) {
      throw new Error(`${fnName}: malformed bigint field ${key}`);
    }
    parsed = BigInt(value);
  } else if (typeof value === "string") {
    const text = value.trim();
    if (!/^-?\d+$/.test(text)) {
      throw new Error(`${fnName}: malformed bigint field ${key}`);
    }
    parsed = BigInt(text);
  } else {
    throw new Error(`${fnName}: malformed bigint field ${key}`);
  }

  return parsed.toString();
}

function isClientServiceType(value: unknown): value is ClientServiceType {
  return value === "monthly" || value === "tax";
}

function isClientServiceAccessStatus(value: unknown): value is ClientServiceAccessStatus {
  return value === "pending_setup" || value === "granted" || value === "revoked";
}

function readNullableServiceTypeField(row: Record<string, unknown>, key: string, fnName: string): ClientServiceType | null {
  const value = row[key];
  if (value == null) return null;
  if (!isClientServiceType(value)) {
    throw new Error(`${fnName}: malformed service type field ${key}`);
  }
  return value;
}

function readNullableAccessStatusField(row: Record<string, unknown>, key: string, fnName: string): ClientServiceAccessStatus | null {
  const value = row[key];
  if (value == null) return null;
  if (!isClientServiceAccessStatus(value)) {
    throw new Error(`${fnName}: malformed access status field ${key}`);
  }
  return value;
}

function assertAppliedReasonConsistency(applied: boolean, reason: string | null, fnName: string): void {
  if (applied && reason != null) {
    throw new Error(`${fnName}: contradictory RPC response (applied=true with refusal reason)`);
  }
  if (!applied && reason == null) {
    throw new Error(`${fnName}: contradictory RPC response (applied=false without refusal reason)`);
  }
}

export function classifyServiceInviteIssueReason(reason: string | null): ServiceInviteRetryClassification | null {
  if (!reason) return null;
  if (
    reason === "token_retry_pending" ||
    reason === "token_retry_expired" ||
    reason === "token_retry_historical" ||
    reason === "token_conflict" ||
    reason === "stale_scope_revision" ||
    reason === "service_invites_not_activated"
  ) {
    return reason;
  }
  return null;
}

export async function authorizeClientServiceAccessAdminV2(input: {
  actorPortalUserId: number;
  actorSupabaseUid: string;
  recipientPortalUserId: number;
  tenantSlug: string;
  serviceType: ClientServiceType;
  expectedAccessStatus: ServiceAuthorizationExpectedStatus;
  expectedScopeRevision: ServiceScopeRevision | number | bigint | null;
}): Promise<AuthorizeClientServiceAccessAdminV2Result> {
  const fnName = "authorizeClientServiceAccessAdminV2";
  const tenantSlug = sanitizeTenantSlug(input.tenantSlug);
  const actorSupabaseUid = String(input.actorSupabaseUid || "").trim();

  if (!isSafeIntegerId(input.actorPortalUserId) || !isSafeIntegerId(input.recipientPortalUserId) || !tenantSlug || !actorSupabaseUid) {
    return { applied: false, scopeRevision: null, accessStatus: null, invalidatedInviteCount: 0, reason: "invalid_input" };
  }

  if (!isClientServiceType(input.serviceType)) {
    return { applied: false, scopeRevision: null, accessStatus: null, invalidatedInviteCount: 0, reason: "invalid_input" };
  }

  if (input.expectedAccessStatus === "missing") {
    if (input.expectedScopeRevision != null) {
      return { applied: false, scopeRevision: null, accessStatus: null, invalidatedInviteCount: 0, reason: "expected_revision_must_be_null_for_missing" };
    }
  } else {
    if (input.expectedScopeRevision == null) {
      return { applied: false, scopeRevision: null, accessStatus: null, invalidatedInviteCount: 0, reason: "expected_revision_required" };
    }
  }

  const expectedScopeRevision = normalizeScopeRevisionInput(input.expectedScopeRevision, "expectedScopeRevision");

  const { data, error } = await supabase.rpc("authorize_client_service_access_admin_v2", {
    p_actor_portal_user_id: input.actorPortalUserId,
    p_actor_supabase_uid: actorSupabaseUid,
    p_recipient_portal_user_id: input.recipientPortalUserId,
    p_tenant_slug: tenantSlug,
    p_service_type: input.serviceType,
    p_expected_access_status: input.expectedAccessStatus,
    p_expected_scope_revision: expectedScopeRevision,
  });

  if (error) {
    throwRpcTransportError(fnName, error);
  }

  const row = toRpcRow(data, fnName);
  const applied = readBooleanField(row, "applied", fnName);
  const reason = readNullableTextField(row, "reason", fnName);
  assertAppliedReasonConsistency(applied, reason, fnName);

  return {
    applied: readBooleanField(row, "applied", fnName),
    scopeRevision: readNullableScopeRevision(row, "scope_revision", fnName),
    accessStatus: readNullableAccessStatusField(row, "access_status", fnName),
    invalidatedInviteCount: readNonNegativeIntegerField(row, "invalidated_invite_count", fnName),
    reason: readNullableTextField(row, "reason", fnName),
  };
}

export async function issueClientServiceInviteAdminV2(input: {
  actorPortalUserId: number;
  actorSupabaseUid: string;
  recipientPortalUserId: number;
  tenantSlug: string;
  serviceType: ClientServiceType;
  inviteToken: string;
  supabaseLink: string;
  expectedEmail: string;
  expiresAtIso: string;
  expectedScopeRevision: ServiceScopeRevision | number | bigint;
}): Promise<IssueClientServiceInviteAdminV2Result> {
  const fnName = "issueClientServiceInviteAdminV2";
  const tenantSlug = sanitizeTenantSlug(input.tenantSlug);
  const actorSupabaseUid = String(input.actorSupabaseUid || "").trim();
  const inviteToken = String(input.inviteToken || "").trim();
  const supabaseLink = String(input.supabaseLink || "").trim();
  const expectedEmail = String(input.expectedEmail || "").trim().toLowerCase();
  const expiresAtIso = String(input.expiresAtIso || "").trim();

  if (
    !isSafeIntegerId(input.actorPortalUserId) ||
    !isSafeIntegerId(input.recipientPortalUserId) ||
    !tenantSlug ||
    !actorSupabaseUid ||
    !isClientServiceType(input.serviceType) ||
    !inviteToken ||
    !supabaseLink ||
    !expectedEmail ||
    !expiresAtIso
  ) {
    return {
      applied: false,
      inviteId: null,
      inviteToken: null,
      tenantSlug: null,
      serviceType: null,
      scopeRevision: null,
      replacedCount: 0,
      actionablePending: false,
      reason: "invalid_input",
    };
  }

  const expectedScopeRevision = normalizeScopeRevisionInput(input.expectedScopeRevision, "expectedScopeRevision");

  const { data, error } = await supabase.rpc("issue_client_service_invite_admin_v2", {
    p_actor_portal_user_id: input.actorPortalUserId,
    p_actor_supabase_uid: actorSupabaseUid,
    p_recipient_portal_user_id: input.recipientPortalUserId,
    p_tenant_slug: tenantSlug,
    p_service_type: input.serviceType,
    p_invite_token: inviteToken,
    p_supabase_link: supabaseLink,
    p_expected_email: expectedEmail,
    p_expires_at: expiresAtIso,
    p_expected_scope_revision: expectedScopeRevision,
  });

  if (error) {
    throwRpcTransportError(fnName, error);
  }

  const row = toRpcRow(data, fnName);
  const applied = readBooleanField(row, "applied", fnName);
  const reason = readNullableTextField(row, "reason", fnName);
  assertAppliedReasonConsistency(applied, reason, fnName);

  return {
    applied: readBooleanField(row, "applied", fnName),
    inviteId: readNullableTextField(row, "invite_id", fnName),
    inviteToken: readNullableTextField(row, "invite_token", fnName),
    tenantSlug: readNullableTextField(row, "tenant_slug", fnName),
    serviceType: readNullableServiceTypeField(row, "service_type", fnName),
    scopeRevision: readNullableScopeRevision(row, "scope_revision", fnName),
    replacedCount: readNonNegativeIntegerField(row, "replaced_count", fnName),
    actionablePending: readBooleanField(row, "actionable_pending", fnName),
    reason: readNullableTextField(row, "reason", fnName),
  };
}

export async function acceptPortalInviteServiceAtomicV2(input: {
  inviteToken: string;
  portalUserId: number;
  supabaseUid: string;
  userEmail: string;
}): Promise<AcceptPortalInviteServiceAtomicV2Result> {
  const fnName = "acceptPortalInviteServiceAtomicV2";
  const inviteToken = String(input.inviteToken || "").trim();
  const supabaseUid = String(input.supabaseUid || "").trim();
  const userEmail = String(input.userEmail || "").trim().toLowerCase();

  if (!inviteToken || !isSafeIntegerId(input.portalUserId) || !supabaseUid || !userEmail) {
    return {
      applied: false,
      inviteId: null,
      tenantSlug: null,
      serviceType: null,
      scopeRevision: null,
      membershipApplied: false,
      accessApplied: false,
      inviteUsed: false,
      reason: "invalid_input",
      currentAccessStatus: null,
    };
  }

  const { data, error } = await supabase.rpc("accept_portal_invite_service_atomic_v2", {
    p_invite_token: inviteToken,
    p_portal_user_id: input.portalUserId,
    p_supabase_uid: supabaseUid,
    p_user_email: userEmail,
  });

  if (error) {
    throwRpcTransportError(fnName, error);
  }

  const row = toRpcRow(data, fnName);
  const applied = readBooleanField(row, "applied", fnName);
  const reason = readNullableTextField(row, "reason", fnName);
  assertAppliedReasonConsistency(applied, reason, fnName);

  return {
    applied: readBooleanField(row, "applied", fnName),
    inviteId: readNullableTextField(row, "invite_id", fnName),
    tenantSlug: readNullableTextField(row, "tenant_slug", fnName),
    serviceType: readNullableServiceTypeField(row, "service_type", fnName),
    scopeRevision: readNullableScopeRevision(row, "scope_revision", fnName),
    membershipApplied: readBooleanField(row, "membership_applied", fnName),
    accessApplied: readBooleanField(row, "access_applied", fnName),
    inviteUsed: readBooleanField(row, "invite_used", fnName),
    reason: readNullableTextField(row, "reason", fnName),
    currentAccessStatus: readNullableAccessStatusField(row, "current_access_status", fnName),
  };
}

export async function revokeClientServiceInviteAdminV2(input: {
  actorPortalUserId: number;
  actorSupabaseUid: string;
  inviteId: string;
  expectedScopeRevision: ServiceScopeRevision | number | bigint;
}): Promise<RevokeClientServiceInviteAdminV2Result> {
  const fnName = "revokeClientServiceInviteAdminV2";
  const actorSupabaseUid = String(input.actorSupabaseUid || "").trim();
  const inviteId = String(input.inviteId || "").trim();

  if (!isSafeIntegerId(input.actorPortalUserId) || !actorSupabaseUid || !inviteId) {
    return {
      applied: false,
      inviteId: null,
      tenantSlug: null,
      serviceType: null,
      scopeRevision: null,
      reason: "invalid_input",
    };
  }

  const expectedScopeRevision = normalizeScopeRevisionInput(input.expectedScopeRevision, "expectedScopeRevision");

  const { data, error } = await supabase.rpc("revoke_client_service_invite_admin_v2", {
    p_actor_portal_user_id: input.actorPortalUserId,
    p_actor_supabase_uid: actorSupabaseUid,
    p_invite_id: inviteId,
    p_expected_scope_revision: expectedScopeRevision,
  });

  if (error) {
    throwRpcTransportError(fnName, error);
  }

  const row = toRpcRow(data, fnName);
  const applied = readBooleanField(row, "applied", fnName);
  const reason = readNullableTextField(row, "reason", fnName);
  assertAppliedReasonConsistency(applied, reason, fnName);

  return {
    applied: readBooleanField(row, "applied", fnName),
    inviteId: readNullableTextField(row, "invite_id", fnName),
    tenantSlug: readNullableTextField(row, "tenant_slug", fnName),
    serviceType: readNullableServiceTypeField(row, "service_type", fnName),
    scopeRevision: readNullableScopeRevision(row, "scope_revision", fnName),
    reason: readNullableTextField(row, "reason", fnName),
  };
}

export async function compensateClientServiceInviteDeliveryFailureV2(input: {
  actorPortalUserId: number;
  actorSupabaseUid: string;
  inviteId: string;
  inviteToken: string;
  expectedScopeRevision: ServiceScopeRevision | number | bigint;
  failureClass: DeliveryFailureClassification;
}): Promise<CompensateClientServiceInviteDeliveryFailureV2Result> {
  const fnName = "compensateClientServiceInviteDeliveryFailureV2";
  const actorSupabaseUid = String(input.actorSupabaseUid || "").trim();
  const inviteId = String(input.inviteId || "").trim();
  const inviteToken = String(input.inviteToken || "").trim();

  if (
    !isSafeIntegerId(input.actorPortalUserId) ||
    !actorSupabaseUid ||
    !inviteId ||
    !inviteToken ||
    (input.failureClass !== "definitive_failure" && input.failureClass !== "uncertain_delivery")
  ) {
    return {
      applied: false,
      inviteId: null,
      protectedNewerInvite: false,
      scopeRevision: null,
      reason: "invalid_input",
    };
  }

  const expectedScopeRevision = normalizeScopeRevisionInput(input.expectedScopeRevision, "expectedScopeRevision");

  const { data, error } = await supabase.rpc("compensate_client_service_invite_delivery_failure_v2", {
    p_actor_portal_user_id: input.actorPortalUserId,
    p_actor_supabase_uid: actorSupabaseUid,
    p_invite_id: inviteId,
    p_invite_token: inviteToken,
    p_expected_scope_revision: expectedScopeRevision,
    p_failure_class: input.failureClass,
  });

  if (error) {
    throwRpcTransportError(fnName, error);
  }

  const row = toRpcRow(data, fnName);
  const applied = readBooleanField(row, "applied", fnName);
  const reason = readNullableTextField(row, "reason", fnName);
  assertAppliedReasonConsistency(applied, reason, fnName);

  return {
    applied: readBooleanField(row, "applied", fnName),
    inviteId: readNullableTextField(row, "invite_id", fnName),
    protectedNewerInvite: readBooleanField(row, "protected_newer_invite", fnName),
    scopeRevision: readNullableScopeRevision(row, "scope_revision", fnName),
    reason: readNullableTextField(row, "reason", fnName),
  };
}

export type ClientServiceAccessScopeRecord = {
  portalUserId: number;
  tenantSlug: string;
  serviceType: ClientServiceType;
  accessStatus: ClientServiceAccessStatus;
  scopeRevision: ServiceScopeRevision;
};

export async function getClientServiceAccessScope(input: {
  portalUserId: number;
  tenantSlug: string;
  serviceType: ClientServiceType;
}): Promise<ClientServiceAccessScopeRecord | null> {
  const fnName = "getClientServiceAccessScope";
  const tenantSlug = sanitizeTenantSlug(input.tenantSlug);
  if (!isSafeIntegerId(input.portalUserId) || !tenantSlug || !isClientServiceType(input.serviceType)) {
    return null;
  }

  const { data, error } = await supabase
    .from("client_service_access")
    .select("portal_user_id,tenant_slug,service_type,access_status,scope_revision")
    .eq("portal_user_id", input.portalUserId)
    .eq("tenant_slug", tenantSlug)
    .eq("service_type", input.serviceType)
    .maybeSingle();

  if (error) {
    throwQueryTransportError(fnName, error);
  }

  if (!data) return null;

  const row = data as Record<string, unknown>;
  const serviceType = row.service_type;
  const accessStatus = row.access_status;

  if (!isClientServiceType(serviceType)) {
    throw new Error(`${fnName}: malformed service_type`);
  }
  if (!isClientServiceAccessStatus(accessStatus)) {
    throw new Error(`${fnName}: malformed access_status`);
  }

  const scopeRevision = readNullableScopeRevision(row, "scope_revision", fnName);
  if (!scopeRevision) {
    throw new Error(`${fnName}: missing scope_revision`);
  }

  return {
    portalUserId: readSafeBigintAsNumber(row.portal_user_id, "portal_user_id", fnName),
    tenantSlug: String(row.tenant_slug ?? ""),
    serviceType,
    accessStatus,
    scopeRevision,
  };
}

export type TenantServiceAssignmentScopeRecord = {
  tenantSlug: string;
  serviceType: ClientServiceType;
  serviceStatus: TenantServiceAssignmentStatus;
};

function isTenantServiceAssignmentStatus(value: unknown): value is TenantServiceAssignmentStatus {
  return value === "active" || value === "inactive" || value === "churned";
}

export async function getTenantServiceAssignmentScope(input: {
  tenantSlug: string;
  serviceType: ClientServiceType;
}): Promise<TenantServiceAssignmentScopeRecord | null> {
  const fnName = "getTenantServiceAssignmentScope";
  const tenantSlug = sanitizeTenantSlug(input.tenantSlug);
  if (!tenantSlug || !isClientServiceType(input.serviceType)) return null;

  const { data, error } = await supabase
    .from("tenant_service_assignments")
    .select("tenant_slug,service_type,service_status")
    .eq("tenant_slug", tenantSlug)
    .eq("service_type", input.serviceType)
    .maybeSingle();

  if (error) {
    throwQueryTransportError(fnName, error);
  }

  if (!data) return null;

  const row = data as Record<string, unknown>;
  const serviceType = row.service_type;
  const serviceStatus = row.service_status;

  if (!isClientServiceType(serviceType)) {
    throw new Error(`${fnName}: malformed service_type`);
  }
  if (!isTenantServiceAssignmentStatus(serviceStatus)) {
    throw new Error(`${fnName}: malformed service_status`);
  }

  return {
    tenantSlug: String(row.tenant_slug ?? ""),
    serviceType,
    serviceStatus,
  };
}

export type InvitationRoutingClass =
  | "legacy_client_unscoped"
  | "scoped_client_monthly"
  | "scoped_client_tax"
  | "staff_unscoped"
  | "staff_scoped_invalid"
  | "client_inconsistent"
  | "unknown_invite_type";

export type InvitationRoutingMetadata = {
  invitationId: string;
  inviteToken: string;
  tenantSlug: string;
  inviteType: string;
  serviceType: ClientServiceType | null;
  intendedPortalUserId: number | null;
  normalizedEmail: string;
  status: string;
  expiresAt: string | null;
  revokedAt: string | null;
  routingClass: InvitationRoutingClass;
};

function classifyInvitationRouting(row: {
  inviteType: string;
  serviceType: ClientServiceType | null;
  intendedPortalUserId: number | null;
}): InvitationRoutingClass {
  if (row.inviteType === "client") {
    if (row.serviceType == null && row.intendedPortalUserId == null) return "legacy_client_unscoped";
    if (row.serviceType === "monthly" && row.intendedPortalUserId != null) return "scoped_client_monthly";
    if (row.serviceType === "tax" && row.intendedPortalUserId != null) return "scoped_client_tax";
    return "client_inconsistent";
  }

  if (row.inviteType === "staff") {
    if (row.serviceType == null && row.intendedPortalUserId == null) return "staff_unscoped";
    return "staff_scoped_invalid";
  }

  return "unknown_invite_type";
}

function toInvitationRoutingMetadata(row: Record<string, unknown>, fnName: string): InvitationRoutingMetadata {
  const invitationId = readNullableTextField(row, "id", fnName);
  const inviteToken = readNullableTextField(row, "invite_token", fnName);
  const tenantSlug = readNullableTextField(row, "tenant_slug", fnName);
  const inviteType = readNullableTextField(row, "invite_type", fnName);
  const status = readNullableTextField(row, "status", fnName);

  if (!invitationId || !inviteToken || !tenantSlug || !inviteType || !status) {
    throw new Error(`${fnName}: malformed invitation routing row`);
  }

  const rawServiceType = row.service_type;
  const serviceType = rawServiceType == null ? null : isClientServiceType(rawServiceType) ? rawServiceType : null;

  let intendedPortalUserId: number | null = null;
  if (row.intended_portal_user_id != null) {
    intendedPortalUserId = readSafeBigintAsNumber(row.intended_portal_user_id, "intended_portal_user_id", fnName);
  }

  const normalizedEmail = String(row.email ?? "").trim().toLowerCase();

  const routingClass = classifyInvitationRouting({
    inviteType,
    serviceType,
    intendedPortalUserId,
  });

  return {
    invitationId,
    inviteToken,
    tenantSlug,
    inviteType,
    serviceType,
    intendedPortalUserId,
    normalizedEmail,
    status,
    expiresAt: readNullableTextField(row, "expires_at", fnName),
    revokedAt: readNullableTextField(row, "revoked_at", fnName),
    routingClass,
  };
}

export async function getInvitationRoutingMetadataByToken(inviteToken: string): Promise<InvitationRoutingMetadata | null> {
  const fnName = "getInvitationRoutingMetadataByToken";
  const token = String(inviteToken || "").trim();
  if (!token) return null;

  const { data, error } = await supabase
    .from("portal_invites")
    .select("id,invite_token,tenant_slug,invite_type,service_type,intended_portal_user_id,email,status,expires_at,revoked_at")
    .eq("invite_token", token)
    .maybeSingle();

  if (error) {
    throwQueryTransportError(fnName, error);
  }

  if (!data) return null;
  return toInvitationRoutingMetadata(data as Record<string, unknown>, fnName);
}

export async function getInvitationRoutingMetadataById(inviteId: string): Promise<InvitationRoutingMetadata | null> {
  const fnName = "getInvitationRoutingMetadataById";
  const id = String(inviteId || "").trim();
  if (!id) return null;

  const { data, error } = await supabase
    .from("portal_invites")
    .select("id,invite_token,tenant_slug,invite_type,service_type,intended_portal_user_id,email,status,expires_at,revoked_at")
    .eq("id", id)
    .maybeSingle();

  if (error) {
    throwQueryTransportError(fnName, error);
  }

  if (!data) return null;
  return toInvitationRoutingMetadata(data as Record<string, unknown>, fnName);
}

// ─── Service-aware invitation orchestration (inactive / fail-closed) ─────────

const SERVICE_AWARE_INVITATION_ORCHESTRATION_ENABLED = false as const;

export function isServiceAwareInvitationOrchestrationEnabled(): boolean {
  return SERVICE_AWARE_INVITATION_ORCHESTRATION_ENABLED;
}

export type ServiceAwareActivationEligibility = {
  eligible: boolean;
  reason: ScopedServiceOperationBlockReason | null;
};

export type TrustedServiceOperationContext = {
  actorPortalUserId: number;
  actorSupabaseUid: string;
  recipientPortalUserId: number;
  recipientEmail: string;
  tenantSlug: string;
  serviceType: ClientServiceType;
};

export type ScopedAuthorizationResolution =
  | { kind: "missing" }
  | { kind: "existing"; expectedStatus: ClientServiceAccessStatus; expectedScopeRevision: ServiceScopeRevision | number | bigint };

export type ScopedIssueOperationKind = "issue" | "resend_or_replace";

export type ScopedIssueOperationInput = {
  context: TrustedServiceOperationContext;
  operationKind: ScopedIssueOperationKind;
  expectedScopeRevision: ServiceScopeRevision | number | bigint;
  inviteToken: string;
  supabaseLink: string;
  expiresAtIso: string;
};

export type ScopedIssueDecision = {
  shouldSendEmail: boolean;
  issuanceClass:
    | "new_successful_issuance"
    | "persisted_token_retry_pending"
    | "persisted_token_retry_expired"
    | "persisted_token_retry_historical"
    | "token_conflict"
    | "stale_scope_revision"
    | "service_invites_not_activated"
    | "business_refusal";
};

export type ScopedIssueOrchestrationResult = {
  applied: boolean;
  blocked: boolean;
  reason: string;
  decision: ScopedIssueDecision;
  issuance: IssueClientServiceInviteAdminV2Result | null;
};

export type ScopedAuthorizeOrchestrationResult = {
  applied: boolean;
  blocked: boolean;
  reason: string;
  authorization: AuthorizeClientServiceAccessAdminV2Result | null;
};

export type ScopedRevokeOrchestrationResult = {
  applied: boolean;
  blocked: boolean;
  reason: string;
  revocation: RevokeClientServiceInviteAdminV2Result | null;
};

export type InviteDeliverySubmissionClassification =
  | "provider_submission_accepted"
  | "definitive_submission_failure"
  | "uncertain_submission_outcome";

export type InviteDeliveryEvidence = {
  providerAccepted?: boolean;
  definitiveFailure?: boolean;
  ambiguousFailure?: boolean;
};

export type ScopedCompensationOrchestrationResult = {
  applied: boolean;
  blocked: boolean;
  reason: string;
  eligibleForCompensation: boolean;
  deliveryClassification: InviteDeliverySubmissionClassification;
  compensation: CompensateClientServiceInviteDeliveryFailureV2Result | null;
};

function isLikelyUuid(value: string): boolean {
  const s = String(value || "").trim();
  return /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(s);
}

function normalizeEmailForScopedOps(value: string): string {
  return String(value || "").trim().toLowerCase();
}

function getServiceAwareActivationEligibility(): ServiceAwareActivationEligibility {
  if (!SERVICE_AWARE_INVITATION_ORCHESTRATION_ENABLED) {
    return { eligible: false, reason: "service_aware_invitation_orchestration_disabled" };
  }
  return { eligible: true, reason: null };
}

function validateTrustedServiceOperationContext(context: TrustedServiceOperationContext): { valid: boolean; reason: string | null } {
  const tenantSlug = sanitizeTenantSlug(context.tenantSlug);
  const actorUid = String(context.actorSupabaseUid || "").trim();
  const recipientEmail = normalizeEmailForScopedOps(context.recipientEmail);

  if (!isSafeIntegerId(context.actorPortalUserId)) return { valid: false, reason: "invalid_actor_portal_user_id" };
  if (!isSafeIntegerId(context.recipientPortalUserId)) return { valid: false, reason: "invalid_recipient_portal_user_id" };
  if (!actorUid) return { valid: false, reason: "invalid_actor_supabase_uid" };
  if (!recipientEmail) return { valid: false, reason: "invalid_recipient_email" };
  if (!tenantSlug) return { valid: false, reason: "invalid_tenant_slug" };
  if (!isClientServiceType(context.serviceType)) return { valid: false, reason: "invalid_service_type" };

  return { valid: true, reason: null };
}

function buildDisabledIssueResult(reason: string): ScopedIssueOrchestrationResult {
  return {
    applied: false,
    blocked: true,
    reason,
    decision: {
      shouldSendEmail: false,
      issuanceClass: "service_invites_not_activated",
    },
    issuance: null,
  };
}

function buildDisabledAuthorizeResult(reason: string): ScopedAuthorizeOrchestrationResult {
  return {
    applied: false,
    blocked: true,
    reason,
    authorization: null,
  };
}

function buildDisabledRevokeResult(reason: string): ScopedRevokeOrchestrationResult {
  return {
    applied: false,
    blocked: true,
    reason,
    revocation: null,
  };
}

function buildDisabledCompensationResult(reason: string): ScopedCompensationOrchestrationResult {
  return {
    applied: false,
    blocked: true,
    reason,
    eligibleForCompensation: false,
    deliveryClassification: "uncertain_submission_outcome",
    compensation: null,
  };
}

function classifyIssueDecision(result: IssueClientServiceInviteAdminV2Result): ScopedIssueDecision {
  const reason = result.reason;
  const retryClass = classifyServiceInviteIssueReason(reason);

  if (result.applied && result.actionablePending) {
    return {
      shouldSendEmail: true,
      issuanceClass: "new_successful_issuance",
    };
  }

  switch (retryClass) {
    case "token_retry_pending":
      return { shouldSendEmail: false, issuanceClass: "persisted_token_retry_pending" };
    case "token_retry_expired":
      return { shouldSendEmail: false, issuanceClass: "persisted_token_retry_expired" };
    case "token_retry_historical":
      return { shouldSendEmail: false, issuanceClass: "persisted_token_retry_historical" };
    case "token_conflict":
      return { shouldSendEmail: false, issuanceClass: "token_conflict" };
    case "stale_scope_revision":
      return { shouldSendEmail: false, issuanceClass: "stale_scope_revision" };
    case "service_invites_not_activated":
      return { shouldSendEmail: false, issuanceClass: "service_invites_not_activated" };
    default:
      return { shouldSendEmail: false, issuanceClass: "business_refusal" };
  }
}

export function classifyInviteDeliverySubmissionOutcome(evidence: InviteDeliveryEvidence): InviteDeliverySubmissionClassification {
  if (evidence.providerAccepted === true) return "provider_submission_accepted";
  if (evidence.definitiveFailure === true && evidence.ambiguousFailure !== true) return "definitive_submission_failure";
  return "uncertain_submission_outcome";
}

export async function orchestrateInitialServiceAuthorization(input: {
  context: TrustedServiceOperationContext;
}): Promise<ScopedAuthorizeOrchestrationResult> {
  const eligibility = getServiceAwareActivationEligibility();
  if (!eligibility.eligible) {
    return buildDisabledAuthorizeResult(eligibility.reason ?? "service_aware_invitation_orchestration_disabled");
  }

  const contextCheck = validateTrustedServiceOperationContext(input.context);
  if (!contextCheck.valid) {
    return { applied: false, blocked: false, reason: contextCheck.reason ?? "invalid_context", authorization: null };
  }

  const authorization = await authorizeClientServiceAccessAdminV2({
    actorPortalUserId: input.context.actorPortalUserId,
    actorSupabaseUid: String(input.context.actorSupabaseUid).trim(),
    recipientPortalUserId: input.context.recipientPortalUserId,
    tenantSlug: sanitizeTenantSlug(input.context.tenantSlug),
    serviceType: input.context.serviceType,
    expectedAccessStatus: "missing",
    expectedScopeRevision: null,
  });

  return {
    applied: authorization.applied,
    blocked: false,
    reason: authorization.reason ?? (authorization.applied ? "authorized" : "authorization_refused"),
    authorization,
  };
}

export async function orchestrateFreshRevokedServiceAuthorization(input: {
  context: TrustedServiceOperationContext;
  expectedScopeRevision: ServiceScopeRevision | number | bigint;
}): Promise<ScopedAuthorizeOrchestrationResult> {
  const eligibility = getServiceAwareActivationEligibility();
  if (!eligibility.eligible) {
    return buildDisabledAuthorizeResult(eligibility.reason ?? "service_aware_invitation_orchestration_disabled");
  }

  const contextCheck = validateTrustedServiceOperationContext(input.context);
  if (!contextCheck.valid) {
    return { applied: false, blocked: false, reason: contextCheck.reason ?? "invalid_context", authorization: null };
  }

  const authorization = await authorizeClientServiceAccessAdminV2({
    actorPortalUserId: input.context.actorPortalUserId,
    actorSupabaseUid: String(input.context.actorSupabaseUid).trim(),
    recipientPortalUserId: input.context.recipientPortalUserId,
    tenantSlug: sanitizeTenantSlug(input.context.tenantSlug),
    serviceType: input.context.serviceType,
    expectedAccessStatus: "revoked",
    expectedScopeRevision: input.expectedScopeRevision,
  });

  return {
    applied: authorization.applied,
    blocked: false,
    reason: authorization.reason ?? (authorization.applied ? "authorized" : "authorization_refused"),
    authorization,
  };
}

export async function orchestrateServiceInviteIssuanceWithExistingAuthorization(input: ScopedIssueOperationInput): Promise<ScopedIssueOrchestrationResult> {
  // This orchestration requires an existing pending_setup/granted authorization scope.
  // It must never perform initial/fresh authorization implicitly.
  const eligibility = getServiceAwareActivationEligibility();
  if (!eligibility.eligible) {
    return buildDisabledIssueResult(eligibility.reason ?? "service_aware_invitation_orchestration_disabled");
  }

  const contextCheck = validateTrustedServiceOperationContext(input.context);
  if (!contextCheck.valid) {
    return {
      applied: false,
      blocked: false,
      reason: contextCheck.reason ?? "invalid_context",
      decision: { shouldSendEmail: false, issuanceClass: "business_refusal" },
      issuance: null,
    };
  }

  const tenantSlug = sanitizeTenantSlug(input.context.tenantSlug);
  const recipientEmail = normalizeEmailForScopedOps(input.context.recipientEmail);

  const serviceAssignment = await getTenantServiceAssignmentScope({
    tenantSlug,
    serviceType: input.context.serviceType,
  });

  if (!serviceAssignment) {
    return {
      applied: false,
      blocked: false,
      reason: "service_assignment_missing",
      decision: { shouldSendEmail: false, issuanceClass: "business_refusal" },
      issuance: null,
    };
  }

  const accessScope = await getClientServiceAccessScope({
    portalUserId: input.context.recipientPortalUserId,
    tenantSlug,
    serviceType: input.context.serviceType,
  });

  if (!accessScope) {
    return {
      applied: false,
      blocked: false,
      reason: "authorization_missing",
      decision: { shouldSendEmail: false, issuanceClass: "business_refusal" },
      issuance: null,
    };
  }

  if (accessScope.accessStatus !== "pending_setup" && accessScope.accessStatus !== "granted") {
    return {
      applied: false,
      blocked: false,
      reason: "authorization_not_issuable",
      decision: { shouldSendEmail: false, issuanceClass: "business_refusal" },
      issuance: null,
    };
  }

  const normalizedExpected = normalizeScopeRevisionInput(input.expectedScopeRevision, "expectedScopeRevision");
  if (normalizedExpected == null || normalizedExpected !== accessScope.scopeRevision) {
    return {
      applied: false,
      blocked: false,
      reason: "stale_scope_revision",
      decision: { shouldSendEmail: false, issuanceClass: "stale_scope_revision" },
      issuance: null,
    };
  }

  const issuance = await issueClientServiceInviteAdminV2({
    actorPortalUserId: input.context.actorPortalUserId,
    actorSupabaseUid: String(input.context.actorSupabaseUid || "").trim(),
    recipientPortalUserId: input.context.recipientPortalUserId,
    tenantSlug,
    serviceType: input.context.serviceType,
    inviteToken: String(input.inviteToken || "").trim(),
    supabaseLink: String(input.supabaseLink || "").trim(),
    expectedEmail: recipientEmail,
    expiresAtIso: String(input.expiresAtIso || "").trim(),
    expectedScopeRevision: normalizedExpected,
  });

  const decision = classifyIssueDecision(issuance);

  return {
    applied: issuance.applied,
    blocked: false,
    reason: issuance.reason ?? (issuance.applied ? "issued" : "issuance_refused"),
    decision,
    issuance,
  };
}

export async function orchestrateServiceInviteReplacementOrResendWithExistingAuthorization(input: ScopedIssueOperationInput): Promise<ScopedIssueOrchestrationResult> {
  // Explicitly separate resend/replacement from authorization transitions.
  // This path never auto-authorizes missing/revoked scopes.
  return orchestrateServiceInviteIssuanceWithExistingAuthorization({
    ...input,
    operationKind: "resend_or_replace",
  });
}

export async function orchestrateServiceInviteExactRevocation(input: {
  actorPortalUserId: number;
  actorSupabaseUid: string;
  inviteId: string;
  expectedScopeRevision: ServiceScopeRevision | number | bigint;
}): Promise<ScopedRevokeOrchestrationResult> {
  const eligibility = getServiceAwareActivationEligibility();
  if (!eligibility.eligible) {
    return buildDisabledRevokeResult(eligibility.reason ?? "service_aware_invitation_orchestration_disabled");
  }

  const actorUid = String(input.actorSupabaseUid || "").trim();
  if (!isSafeIntegerId(input.actorPortalUserId) || !actorUid || !isLikelyUuid(input.inviteId)) {
    return { applied: false, blocked: false, reason: "invalid_input", revocation: null };
  }

  const revocation = await revokeClientServiceInviteAdminV2({
    actorPortalUserId: input.actorPortalUserId,
    actorSupabaseUid: actorUid,
    inviteId: input.inviteId,
    expectedScopeRevision: input.expectedScopeRevision,
  });

  return {
    applied: revocation.applied,
    blocked: false,
    reason: revocation.reason ?? (revocation.applied ? "revoked" : "revocation_refused"),
    revocation,
  };
}

export async function orchestrateScopedInviteDeliveryCompensation(input: {
  actorPortalUserId: number;
  actorSupabaseUid: string;
  inviteId: string;
  inviteToken: string;
  expectedScopeRevision: ServiceScopeRevision | number | bigint;
  deliveryEvidence: InviteDeliveryEvidence;
}): Promise<ScopedCompensationOrchestrationResult> {
  const eligibility = getServiceAwareActivationEligibility();
  if (!eligibility.eligible) {
    return buildDisabledCompensationResult(eligibility.reason ?? "service_aware_invitation_orchestration_disabled");
  }

  const deliveryClassification = classifyInviteDeliverySubmissionOutcome(input.deliveryEvidence);

  if (deliveryClassification !== "definitive_submission_failure") {
    return {
      applied: false,
      blocked: false,
      reason: "compensation_not_eligible_for_uncertain_or_accepted_delivery",
      eligibleForCompensation: false,
      deliveryClassification,
      compensation: null,
    };
  }

  const actorUid = String(input.actorSupabaseUid || "").trim();
  const inviteToken = String(input.inviteToken || "").trim();

  if (!isSafeIntegerId(input.actorPortalUserId) || !actorUid || !isLikelyUuid(input.inviteId) || !inviteToken) {
    return {
      applied: false,
      blocked: false,
      reason: "invalid_input",
      eligibleForCompensation: false,
      deliveryClassification,
      compensation: null,
    };
  }

  const compensation = await compensateClientServiceInviteDeliveryFailureV2({
    actorPortalUserId: input.actorPortalUserId,
    actorSupabaseUid: actorUid,
    inviteId: input.inviteId,
    inviteToken,
    expectedScopeRevision: input.expectedScopeRevision,
    failureClass: "definitive_failure",
  });

  return {
    applied: compensation.applied,
    blocked: false,
    reason: compensation.reason ?? (compensation.applied ? "compensated" : "compensation_refused"),
    eligibleForCompensation: true,
    deliveryClassification,
    compensation,
  };
}
