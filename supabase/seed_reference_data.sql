--
-- PostgreSQL database dump
--

\restrict xtDzVOEurcwwJXwhr79oUdRRjKnzz6NV5sYcaONaZ9QxWLh8827IyMQt6BwmBcU

-- Dumped from database version 17.12
-- Dumped by pg_dump version 17.12 (Ubuntu 17.12-1.pgdg22.04+1)

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Data for Name: subjects; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.subjects (id, name, created_at) FROM stdin;
be780b8c-6e8b-46f9-b344-359ccc2d5240	수학1	2026-12-29 05:01:14.570728+00
c1e8d153-f0fe-4328-8e18-30d058e1178d	수학2	2026-12-29 05:01:14.570728+00
c863ce92-2512-4c4c-9e99-d4f3f5ea3e32	확률과 통계	2026-12-29 05:01:14.570728+00
3c3cbabd-b4be-4dc3-acca-0019b24a2b23	미적분	2026-12-29 05:01:14.570728+00
5e112ee9-a900-44e1-ab64-ca3e0c18757f	기하	2026-12-29 05:01:14.570728+00
c31877c8-5c19-4b97-997d-c509e8f0d683	공통수학1	2026-12-29 05:01:14.570728+00
72c4610b-f0b8-4299-b2ba-0ac62e8e5253	공통수학2	2026-12-29 05:01:14.570728+00
c87e8ed3-9c1e-4f64-9196-12012b59c61f	미적분1	2026-12-29 05:01:15.440604+00
0e369025-42ed-4b25-8848-f170cc1195c5	대수	2026-12-29 05:01:15.440604+00
1c0cf635-2453-4846-9e1e-fcbb965f4d44	미적분2	2026-12-29 05:01:15.440604+00
\.


--
-- Data for Name: textbooks; Type: TABLE DATA; Schema: public; Owner: -
--

COPY public.textbooks (id, name, created_at, is_active) FROM stdin;
5db29bb9-d2f4-425c-ae8f-62cf90549550	DETAIL	2026-12-29 05:01:14.570728+00	t
50c2e775-2299-4a18-9b31-b5bb710b2042	DERIVE	2026-12-29 05:01:14.570728+00	t
14c1945f-1795-45a9-b969-a344e72b61e8	DEVOTE	2026-12-29 05:01:14.570728+00	t
2040e83c-1bca-4a95-b0b3-37b0439fddb0	DECISIVE	2026-12-29 05:01:14.570728+00	t
ae7c8401-cc40-4bcf-9ef7-3cc879daa5f0	DETERMINE	2026-12-29 05:01:14.570728+00	t
70212745-9923-4836-8a7f-549599fc0550	외부교재	2026-12-29 05:01:14.979601+00	t
f99ba77a-a11e-4a3b-a51b-d87e59060b40	DEVELOP	2026-12-29 05:01:14.570728+00	t
e4d79027-595b-4bc5-942c-80d6ab5660cb	DEEP	2026-12-29 05:01:14.570728+00	t
905c5c8c-be4f-4918-bd0c-252cab1ee135	ALPHA	2026-12-29 05:01:15.440604+00	t
bafe53dc-8dda-4755-b4bd-c3fb80b3d781	BETA	2026-12-29 05:01:15.440604+00	t
085826a2-7d86-4c9b-8e5d-154e5b634768	GAMMA	2026-12-29 05:01:15.440604+00	t
3b3db9e2-0740-4031-bf36-a8a7a65f8c62	OMEGA	2026-12-29 05:01:15.440604+00	t
f502d7c3-ebb4-4622-84f1-3483dded39ba	내신대비서	2026-12-29 05:01:15.440604+00	t
\.


--
-- PostgreSQL database dump complete
--

\unrestrict xtDzVOEurcwwJXwhr79oUdRRjKnzz6NV5sYcaONaZ9QxWLh8827IyMQt6BwmBcU

