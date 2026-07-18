# Architecture Overview

Smart Resource Connect utilizes a modern, cloud-based architecture designed for scalability, ease of deployment, and global accessibility. It follows a decoupled Jamstack approach, separating frontend user interfaces from backend data services, ensuring fast performance and robust security.

## Key Technologies

- **Frontend:** Next.js (React)
- **Deployment & Hosting:** Netlify
- **Code Repository:** GitHub
- **Design System:** Tailwind CSS
- **HTTP Client:** Axios
- **Backend Database & Authentication:** Supabase
- **CDN and Security:** Cloudflare 

## Matching Algorithm Implementation

Matching is implemented by the `/api/match` endpoint. It accepts either a
`surplusId` or `demandId`, evaluates compatible listings using the weighted
scoring contract in [API Specifications](api-specifications.md#matching-endpoint),
and returns matches in descending score order. The [Open Standard
Documentation](open-standard.md) is the source of truth for the listing
fields used by the matcher.
