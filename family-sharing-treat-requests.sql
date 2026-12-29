-- ChoreChamp family-sharing: treat requests
-- Run this in Supabase SQL Editor for the ChoreChamp project.
-- Children can request treats for their own profile, but only parents can approve/reject.

CREATE TABLE IF NOT EXISTS public.treat_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  family_id uuid NOT NULL REFERENCES public.families(id) ON DELETE CASCADE,
  profile_id text NOT NULL,
  treat_name text NOT NULL,
  points_cost integer NOT NULL CHECK (points_cost > 0),
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'approved', 'rejected')),
  submitted_by uuid NOT NULL REFERENCES auth.users(id),
  created_at timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE public.treat_requests ENABLE ROW LEVEL SECURITY;

GRANT SELECT, INSERT, UPDATE ON public.treat_requests TO authenticated;

DROP POLICY IF EXISTS "Children can request their own treats" ON public.treat_requests;
CREATE POLICY "Children can request their own treats"
ON public.treat_requests
FOR INSERT
TO authenticated
WITH CHECK (
  submitted_by = auth.uid()
  AND status = 'pending'
  AND EXISTS (
    SELECT 1
    FROM public.family_members fm
    WHERE fm.family_id = treat_requests.family_id
      AND fm.user_id = auth.uid()
      AND fm.role = 'child'
      AND fm.profile_id = treat_requests.profile_id
  )
);

DROP POLICY IF EXISTS "Children can view their own treat requests" ON public.treat_requests;
CREATE POLICY "Children can view their own treat requests"
ON public.treat_requests
FOR SELECT
TO authenticated
USING (
  submitted_by = auth.uid()
  AND public.is_family_child(family_id, profile_id)
);

DROP POLICY IF EXISTS "Parents can view treat requests" ON public.treat_requests;
CREATE POLICY "Parents can view treat requests"
ON public.treat_requests
FOR SELECT
TO authenticated
USING (public.is_family_parent(family_id));

DROP POLICY IF EXISTS "Parents can approve or reject treat requests" ON public.treat_requests;
CREATE POLICY "Parents can approve or reject treat requests"
ON public.treat_requests
FOR UPDATE
TO authenticated
USING (public.is_family_parent(family_id))
WITH CHECK (public.is_family_parent(family_id));
